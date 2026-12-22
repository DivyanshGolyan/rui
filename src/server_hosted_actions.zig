const std = @import("std");
const action_attempt = @import("action_attempt.zig");
const Admission = @import("execution_turn.zig").Admission;
const Lifecycle = @import("server_host.zig").Lifecycle;
const server_github_pr_watch = @import("server_github_pr_watch.zig");
const server_mcp = @import("server_mcp.zig");
const McpToolCalls = @import("server_mcp_tools.zig").Calls;
const server_read_image = @import("server_read_image.zig");
const server_timer = @import("server_timer.zig");
const store = @import("store.zig");
const tool_result = @import("tool_result.zig");

pub const HostedActions = struct {
    mcp: server_mcp.Calls = .{},
    mcp_tools: McpToolCalls = .{},
    images: server_read_image.Calls = .{},
    watches: server_github_pr_watch.Calls = .{},
    timers: server_timer.Calls = .{},

    pub fn init(environment: ?*const std.process.Environ.Map, fixture_origin: ?[]const u8) HostedActions {
        var self: HostedActions = .{ .watches = .{ .environment = environment } };
        self.watches.useFixtureOrigin(fixture_origin);
        return self;
    }

    pub fn any(self: *const HostedActions) bool {
        inline for (comptime std.meta.fieldNames(HostedActions)) |name| {
            if (@field(self, name).any()) return true;
        }
        return false;
    }

    pub fn contains(self: *const HostedActions, action_id: u64) bool {
        inline for (comptime std.meta.fieldNames(HostedActions)) |name| {
            if (@field(self, name).contains(action_id)) return true;
        }
        return false;
    }

    pub fn shortPolls(self: *const HostedActions, comptime wait: enum { transport, bash }) bool {
        if (wait == .transport) return self.mcp.any();
        inline for (comptime std.meta.fieldNames(HostedActions)) |name| {
            if (comptime !std.mem.eql(u8, name, "timers")) {
                if (@field(self, name).any()) return true;
            }
        }
        return false;
    }

    pub fn service(self: *HostedActions, parts: action_attempt.Parts, results: tool_result.Results, servers: server_mcp.Servers, lifecycle: *const Lifecycle, clock: anytype, controls: u64, comptime after_mcp: anytype, after_mcp_args: anytype) bool {
        const call_progress = self.mcp.service(parts, results, servers);
        const management_progress = self.mcp_tools.service(false);
        const between_progress = @call(.auto, after_mcp, after_mcp_args);
        const image_progress = self.images.service(results);
        const watch_progress = self.watches.service(results);
        const timer_progress = self.timers.service(results.allocator, lifecycle, clock, controls);
        return call_progress or management_progress or between_progress or image_progress or watch_progress or timer_progress;
    }

    pub fn admit(self: *HostedActions, comptime kind: std.meta.Tag(store.CoreWork), call: anytype, parts: action_attempt.Parts, results: tool_result.Results, servers: server_mcp.Servers, management: anytype) Admission {
        return switch (kind) {
            .mcp => self.mcp.admit(parts, results, servers, call),
            .read_image => self.images.admit(parts, results, call),
            .github_pr_watch => self.watches.admit(parts, results, call),
            .timer => self.timers.admit(parts, results.allocator, results.io, call),
            .action => self.mcp_tools.admit(parts, results.allocator, results.io, management, call),
            else => comptime unreachable,
        };
    }

    pub fn shutdown(self: *HostedActions, results: tool_result.Results, comptime release_slots: anytype, release_slots_args: anytype) void {
        _ = self.mcp_tools.service(true);
        self.timers.shutdown(results.allocator);
        self.watches.shutdown(results);
        self.mcp.shutdown(results);
        @call(.auto, release_slots, release_slots_args);
        self.images.shutdown(results);
    }
};

test "every kind keeps the Host busy, and all but timers keep the loop on its short Bash poll" {
    var hosted: HostedActions = .{};
    try std.testing.expect(!hosted.any() and !hosted.shortPolls(.bash) and !hosted.shortPolls(.transport));
    var call: std.meta.Child(@TypeOf(hosted.mcp.entries.items)) = undefined;
    var job: std.meta.Child(std.meta.Child(@TypeOf(hosted.mcp_tools.first))) = undefined;
    var image: [1]std.meta.Child(@TypeOf(hosted.images.tracked.entries.items)) = undefined;
    var watch: [1]std.meta.Child(@TypeOf(hosted.watches.tracked.entries.items)) = undefined;
    var timer: [1]std.meta.Child(@TypeOf(hosted.timers.tracked.entries.items)) = undefined;
    for (std.enums.values(std.meta.FieldEnum(HostedActions))) |kind| {
        hosted = .{};
        switch (kind) {
            .mcp => hosted.mcp.entries.items = (&call)[0..1],
            .mcp_tools => hosted.mcp_tools.first = &job,
            .images => hosted.images.tracked.entries.items = &image,
            .watches => hosted.watches.tracked.entries.items = &watch,
            .timers => hosted.timers.tracked.entries.items = &timer,
        }
        try std.testing.expect(hosted.any());
        try std.testing.expectEqual(kind != .timers, hosted.shortPolls(.bash));
        try std.testing.expectEqual(kind == .mcp, hosted.shortPolls(.transport));
    }
}
