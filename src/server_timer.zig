const std = @import("std");
const action_attempt = @import("action_attempt.zig");
const store = @import("store.zig");
const tool_record = @import("tool_record.zig");
const arguments = @import("timer_arguments.zig");
const Interval = @import("timer_interval.zig").Interval;
const Timestamp = std.Io.Clock.Timestamp;
pub const timeout_ms = 24 * std.time.ms_per_hour;

pub const labels: action_attempt.Labels = .{
    .admission = "timer admission",
    .custody = "timer custody",
    .stop = "timer stop",
    .result = "timer resolution",
    .failure = "timer resolution",
};

pub const Active = struct {
    key_buffer: [32]u8 = undefined,
    attempt: action_attempt.Attempt,
    sender: @FieldType(store.ActionExecutionInput, "sender_handle"),
    message: @FieldType(arguments.Arguments, "message"),
    interval: Interval = undefined,

    pub const expired: action_attempt.Resolution = .{ .text = .{ .code = .timed_out, .text = "The recurring timer reached its 24-hour limit." } };
    pub const stopped: action_attempt.Resolution = .{ .text = .{ .code = .cancelled, .text = tool_record.Runner.timer.stoppedText(false, "") } };

    pub fn due(self: *Active, now_ns: i96) union(enum) { waiting, expired, tick: []const u8 } {
        return switch (self.interval.advance(now_ns)) {
            .waiting => .waiting,
            .expired => .expired,
            .tick => |ordinal| .{ .tick = std.fmt.bufPrint(&self.key_buffer, "timer/{d}", .{ordinal}) catch unreachable },
        };
    }

    pub fn publish(self: *Active, unit: *store.LaneUnit, key: []const u8) !bool {
        return unit.submit(.{ .publish = .{ .session = self.attempt.binding.session, .handle = self.sender.slice(), .key = key, .bytes = self.message.slice() } });
    }

    pub fn afterPublication(result: @import("action_publication.zig").Published) ?action_attempt.Resolution {
        return switch (result) {
            .held, .delivered, .fenced => null,
            .refused => |refusal| switch (refusal) {
                .backlog_full => null,
                .stopped => stopped,
                .resolved, .unknown_handle, .conflict, .too_large => .{ .fence = .{ .phase = "timer publication refusal", .fault = .{ .store = error.UnexpectedTimerPublicationRefusal } } },
            },
        };
    }

    pub fn destroy(self: *Active, allocator: std.mem.Allocator) void {
        const closing = self.attempt.close();
        allocator.destroy(self);
        closing.finish();
    }
};

pub fn launchTimer(active: *Active, io: std.Io, input: *const store.ActionExecutionInput, parsed: arguments.Arguments, ticket: store.Ticket) !void {
    active.sender = input.sender_handle;
    active.message = parsed.message;
    const Launch = struct {
        io: std.Io,
        active: *Active,
        interval_minutes: u16,
        budget_ms: u64,

        fn start(context: @This()) !void {
            const now = Timestamp.now(context.io, .awake);
            context.active.interval = .start(now.raw.nanoseconds, context.interval_minutes, context.budget_ms);
        }
    };
    const launch: Launch = .{ .io = io, .active = active, .interval_minutes = parsed.interval_minutes, .budget_ms = input.timeout_ms };
    switch (active.attempt.launchDurable(.effect, Timestamp.now(io, .awake), ticket, launch, Launch.start)) {
        .started => {},
        .authority, .handoff => |err| return err,
    }
}
