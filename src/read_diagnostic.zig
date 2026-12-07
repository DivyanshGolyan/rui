const std = @import("std");
const ReadPhase = @import("session_departure.zig").ReadPhase;
const reading = @import("session_reading.zig");

/// The Host's account of why a read failed, held until the chat says it. A read that failed while
/// preparing says it at once; any other waits for the reader to be free, and a lost Host drops it.
/// `Failure` is the Host's reply, which the chat writes out when it says it.
pub fn Owed(comptime Failure: type) type {
    return struct {
        pending: ?Pending = null,

        const Self = @This();
        pub const Pending = struct { failure: Failure, phase: ReadPhase, recoverable: bool };
        /// `presented`: the chat said it. `lost`: the Host is lost, so nobody will.
        pub const Event = union(enum) { joined: Pending, presented, lost };

        pub fn update(self: *Self, event: Event) void {
            switch (event) {
                .joined => |joined| {
                    std.debug.assert(self.pending == null);
                    self.pending = joined;
                },
                .presented, .lost => self.pending = null,
            }
        }

        /// What the chat owes, if anything: the failure and the phase it failed in.
        pub fn owing(self: *const Self) ?Pending {
            return self.pending;
        }

        /// Whether the read failed while preparing, so the chat says it without waiting.
        pub fn recoverable(self: *const Self) bool {
            return if (self.pending) |pending| pending.recoverable else false;
        }

        /// Whether the owed failure says the Host fenced this client's dispatch, because another client now owns the Store.
        pub fn fenced(self: *const Self) bool {
            return if (self.pending) |pending| pending.failure.fenced() else false;
        }

        /// Writes the owed failure for the log, if any is owed.
        pub fn writeFailure(self: *const Self, out: *std.Io.Writer) !bool {
            const pending = self.pending orelse return false;
            try pending.failure.write(out);
            return true;
        }

        /// Writes the notice the chat says for the owed failure: what is unavailable, then why.
        pub fn writeNotice(self: *const Self, inspection: reading.Inspection, out: *std.Io.Writer) !void {
            const pending = self.pending.?;
            try out.writeAll(switch (reading.unavailable(pending.phase, inspection)) {
                .say => |said| said.words,
                .copy => reading.copy_unavailable.words,
            });
            try out.writeAll(" ");
            try pending.failure.write(out);
        }
    };
}

test "a read's diagnostic is owed until said or the Host is lost" {
    const Step = enum { joined_prepare, joined_render, joined_fenced, presented, lost };
    const Case = struct { steps: []const Step, owed: ?u8, recoverable: bool = false, fenced: bool = false };
    const cases = [_]Case{
        .{ .steps = &.{}, .owed = null },
        .{ .steps = &.{.joined_render}, .owed = 2 },
        .{ .steps = &.{.joined_prepare}, .owed = 1, .recoverable = true },
        .{ .steps = &.{.joined_fenced}, .owed = 3, .fenced = true },
        .{ .steps = &.{ .joined_prepare, .presented }, .owed = null },
        .{ .steps = &.{ .joined_fenced, .lost }, .owed = null },
        .{ .steps = &.{ .joined_render, .presented, .joined_prepare }, .owed = 1, .recoverable = true },
    };
    const Failure = struct {
        id: u8,
        pub fn fenced(self: @This()) bool {
            return self.id == 3;
        }
    };
    const D = Owed(Failure);
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var diagnostic: D = .{};
        for (case.steps) |step| diagnostic.update(switch (step) {
            .joined_prepare => .{ .joined = .{ .failure = .{ .id = 1 }, .phase = .permission, .recoverable = true } },
            .joined_render => .{ .joined = .{ .failure = .{ .id = 2 }, .phase = .activity, .recoverable = false } },
            .joined_fenced => .{ .joined = .{ .failure = .{ .id = 3 }, .phase = .activity, .recoverable = false } },
            .presented => .presented,
            .lost => .lost,
        });
        try std.testing.expectEqual(case.owed, if (diagnostic.owing()) |owed| owed.failure.id else null);
        try std.testing.expectEqual(case.recoverable, diagnostic.recoverable());
        try std.testing.expectEqual(case.fenced, diagnostic.fenced());
    }
}
