//! The chat screen's send of a message or decision: where it goes, what it carries, how far it got and what the
//! Host made of it. SessionSubmission runs the send's I/O over this state. `Loan` is the draft's claim on the text
//! being sent; the core carries it and never looks inside.
const std = @import("std");
const original_state = @import("submission_state.zig");
const queue_lifecycle = @import("queue_lifecycle.zig");
const protocol = @import("protocol.zig");
const session_id = @import("session_id.zig");

pub const FirstCreation = @import("chat_creation.zig").FirstCreation;

/// The chat a send goes to: one the screen opened, the first chat this send creates, or the chat it created.
pub const Destination = union(enum) { existing: []const u8, prospective, created: [session_id.bytes]u8 };

pub fn Intent(comptime Loan: type) type {
    return union(enum) {
        session_retry: u64,
        message: Loan,
        first_message: struct { ticket: Loan, creation: FirstCreation },
        message_then_deny: struct { ticket: Loan, action: u64 },
        decision: @import("session_consent.zig").Decision,

        pub fn kind(self: @This()) original_state.Kind {
            return switch (self) {
                .message, .first_message, .message_then_deny => .message,
                .decision => .decision,
                .session_retry => .session_retry,
            };
        }

        pub fn ticket(self: @This()) ?Loan {
            return switch (self) {
                .message => |message| message,
                .first_message => |first| first.ticket,
                .message_then_deny => |reason| reason.ticket,
                .decision, .session_retry => null,
            };
        }
    };
}

pub fn Core(comptime Loan: type) type {
    return struct {
        destination: Destination,
        intent: ?Intent(Loan) = null,
        progress: original_state.Progress = .{},
        key: [36]u8 = @splat(0),
        last_error: ?anyerror = null,
        accepted: ?original_state.Accepted = null,
        retry: ?[36]u8 = null,
        retain_message: bool = false,
        queue: queue_lifecycle.State = .{},
        settled_message: ?struct { ticket: Loan, key: [36]u8, store: protocol.Bounded(protocol.max_store_bytes) = .{} } = null,
    };
}

test "an intent names its kind and the draft loan it carries" {
    const Test = Intent(u64);
    try std.testing.expectEqual(original_state.Kind.message, (Test{ .message = 4 }).kind());
    try std.testing.expectEqual(@as(?u64, 4), (Test{ .message_then_deny = .{ .ticket = 4, .action = 9 } }).ticket());
    try std.testing.expectEqual(original_state.Kind.session_retry, (Test{ .session_retry = 1 }).kind());
    try std.testing.expectEqual(@as(?u64, null), (Test{ .session_retry = 1 }).ticket());
}
