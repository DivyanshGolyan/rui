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
};
pub const Frozen = struct { intent: selection.Intent, provider: core.Provider, model: []const u8, key: host_start.ConnectionKey, endpoint: host_start.EndpointEdit };
pub const Host = union(landing.Host) { failed: anyerror, pending: Activation, active: Activation };
pub const Settled = struct { landing: landing.Landing, connected: ?Activation };
pub const Published = struct {
    defaults: anyerror!void,
    activation: anyerror!Activation,
    connection: ?host_start.ConnectionSave = null,

    pub fn host(self: *const Published) Host {
        const activation = self.activation catch |err| return .{ .failed = err };
        if (activation.launch) |launch| if (launch.outcome == .failed) return .{ .failed = launch.outcome.failed.cause.err };
        return if (activation.pending) .{ .pending = activation } else .{ .active = activation };
    }

    pub fn settled(self: *const Published, saved: bool) Settled {
        const facts = self.landed(saved);
        const judged: landing.Landing = .of(facts);
        const connected: ?Activation = if (judged.input != .connected) null else switch (self.host()) {
            .active => |active| with_default: {
                var activation = active;
                activation.default_failed = facts.default_failed;
                break :with_default activation;
            },
            .failed, .pending => null,
        };
        return .{ .landing = judged, .connected = connected };
    }

    fn landed(self: *const Published, saved: bool) landing.Facts {
        return .{
            .connection = if (self.connection) |connection| switch (connection) {
                .saved => .saved,
                .uncertain => .uncertain,
                .failed => |failure| if (failure.cleanup == null) .failed else .failed_uncleaned,
            } else null,
            .default_failed = if (self.defaults) |_| false else |_| true,
            .host = std.meta.activeTag(self.host()),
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
    const Row = struct { published: Published, saved: bool, want: landing.Facts, cause: ?anyerror = null };
    const rows = [_]Row{
        .{ .published = .{ .defaults = {}, .activation = serving }, .saved = false, .want = .{ .connection = null, .default_failed = false, .host = .active, .saved = false } },
        .{ .published = .{ .defaults = {}, .activation = started }, .saved = true, .want = .{ .connection = null, .default_failed = false, .host = .active, .saved = true } },
        .{ .published = .{ .defaults = {}, .activation = pending }, .saved = false, .want = .{ .connection = null, .default_failed = false, .host = .pending, .saved = false } },
        .{ .published = .{ .defaults = {}, .activation = refused }, .saved = false, .want = .{ .connection = null, .default_failed = false, .host = .failed, .saved = false }, .cause = error.HostStartupFailed },
        .{ .published = .{ .defaults = error.AccessDenied, .activation = error.HostReadinessUnconfirmed }, .saved = false, .want = .{ .connection = null, .default_failed = true, .host = .failed, .saved = false }, .cause = error.HostReadinessUnconfirmed },
        .{ .published = .{ .defaults = {}, .activation = serving, .connection = .{ .saved = .{} } }, .saved = false, .want = .{ .connection = .saved, .default_failed = false, .host = .active, .saved = false } },
        .{ .published = .{ .defaults = {}, .activation = error.ConnectionNotActive, .connection = .{ .uncertain = .{ .connection = .{}, .cause = error.InputOutput } } }, .saved = false, .want = .{ .connection = .uncertain, .default_failed = false, .host = .failed, .saved = false }, .cause = error.ConnectionNotActive },
        .{ .published = .{ .defaults = {}, .activation = error.ConnectionNotActive, .connection = .{ .failed = .{ .cause = error.AccessDenied } } }, .saved = false, .want = .{ .connection = .failed, .default_failed = false, .host = .failed, .saved = false }, .cause = error.ConnectionNotActive },
        .{ .published = .{ .defaults = {}, .activation = error.ConnectionNotActive, .connection = .{ .failed = .{ .cause = error.AccessDenied, .cleanup = .{ .cause = error.InputOutput, .key_file = .{} } } } }, .saved = false, .want = .{ .connection = .failed_uncleaned, .default_failed = false, .host = .failed, .saved = false }, .cause = error.ConnectionNotActive },
    };
    for (&rows) |*row| {
        try std.testing.expectEqual(row.want, row.published.landed(row.saved));
        switch (row.published.host()) {
            .failed => |cause| try std.testing.expectEqual(row.cause.?, cause),
            .pending, .active => |activation| {
                const source = try row.published.activation;
                try std.testing.expectEqual(null, row.cause);
                try std.testing.expectEqual(source.pending, activation.pending);
                try std.testing.expectEqual(source.launch != null, activation.launch != null);
            },
        }
    }
}

test "a published sign-in hands on the active Host's activation, marked with the default's failure, only when it connects" {
    const serving: Activation = .{ .binding = .{}, .store = .{} };
    const started: Activation = .{ .binding = .{}, .store = .{}, .launch = .{ .outcome = .{ .ready = .{ .facts = undefined } } } };
    const pending: Activation = .{ .binding = .{}, .store = .{}, .pending = true };
    const refused: Activation = .{ .binding = .{}, .store = .{}, .launch = host_launch.Result.failed(.child_refused, error.HostStartupFailed) };
    const Row = struct { published: Published, connected: bool, default_failed: bool = false, launched: bool = false };
    const rows = [_]Row{
        .{ .published = .{ .defaults = {}, .activation = serving }, .connected = true },
        .{ .published = .{ .defaults = error.AccessDenied, .activation = serving }, .connected = true, .default_failed = true },
        .{ .published = .{ .defaults = {}, .activation = started }, .connected = true, .launched = true },
        .{ .published = .{ .defaults = {}, .activation = serving, .connection = .{ .saved = .{} } }, .connected = true },
        .{ .published = .{ .defaults = {}, .activation = serving, .connection = .{ .uncertain = .{ .connection = .{}, .cause = error.InputOutput } } }, .connected = false },
        .{ .published = .{ .defaults = {}, .activation = serving, .connection = .{ .failed = .{ .cause = error.AccessDenied } } }, .connected = false },
        .{ .published = .{ .defaults = {}, .activation = pending }, .connected = false },
        .{ .published = .{ .defaults = {}, .activation = refused }, .connected = false },
        .{ .published = .{ .defaults = {}, .activation = error.HostReadinessUnconfirmed }, .connected = false },
    };
    for (&rows) |*row| {
        const settled = row.published.settled(false);
        try std.testing.expectEqual(row.connected, settled.landing.input == .connected);
        if (settled.connected) |activation| {
            try std.testing.expect(row.connected);
            try std.testing.expectEqual(row.default_failed, activation.default_failed);
            try std.testing.expectEqual(row.launched, activation.launch != null);
        } else try std.testing.expect(!row.connected);
    }
}
