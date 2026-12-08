//! The Host's answer to one mutation the overview sent (stop, archive, pin), held until it is turned into the
//! overview core's event. The result slot of a running request: runtime, not a person's choice.
const std = @import("std");
const client = @import("client.zig");
const protocol = @import("protocol.zig");
const protocol_reply = @import("protocol_reply.zig");
const view = @import("overview_view.zig");

const Self = @This();

outcome: enum { accepted, failed, unconfirmed } = .failed,
session: view.Reference = undefined,
archive_pending: bool = false,
text: protocol.Bounded(@max(protocol.max_code_bytes, client.Environment.too_large_bytes)) = .{},
handle: protocol.Bounded(protocol.max_key_bytes) = .{},

pub fn refused(code: []const u8) Self {
    var reply: Self = .{};
    reply.text.set(code[0..@min(code.len, protocol.max_code_bytes)]) catch {};
    return reply;
}

pub fn record(self: *Self, sent: anytype, handle: []const u8) error{CanonicalStoreFailure}!void {
    const reply = switch (sent) {
        .failed => {
            self.* = unconfirmed(handle);
            return;
        },
        .done => |reply| reply,
    };
    const answer = reply.answer catch |err| {
        self.* = unconfirmed(handle);
        return switch (err) {
            error.CanonicalStoreFailure => |fenced| fenced,
            else => {},
        };
    };
    var result: Self = switch (answer.result) {
        .accepted => .{ .outcome = .accepted },
        .rejected => |code| refused(code.slice()),
        .conflict => refused("conflict"),
    };
    if (result.outcome == .accepted) {
        const session = reply.context.session.slice();
        const len = @typeInfo(view.Reference).array.len;
        if (session.len == len) result.session = session[0..len].*;
    }
    if (answer.result == .accepted and answer.result.accepted == .session_archive)
        result.archive_pending = answer.result.accepted.session_archive.completion == .pending;
    result.handle.set(handle) catch {};
    self.* = result;
}

pub fn unconfirmed(handle: []const u8) Self {
    var reply: Self = .{ .outcome = .unconfirmed };
    reply.text.set(handle) catch {};
    reply.handle.set(handle) catch {};
    return reply;
}

pub fn archive(self: *const Self, request: view.ArchiveRequest) view.ArchiveResult {
    return .{ .request = request, .outcome = switch (self.outcome) {
        .accepted => .{ .requested = if (self.archive_pending) .pending else .completed },
        .failed => .{ .failed = self.text.slice() },
        .unconfirmed => .{ .unconfirmed = self.text.slice() },
    } };
}

/// The pin request's outcome as the overview core takes it.
pub fn pin(self: *const Self, request: view.PinRequest) view.PinResult {
    return .{ .request = request, .outcome = switch (self.outcome) {
        .accepted => .accepted,
        .failed => .{ .failed = self.text.slice() },
        .unconfirmed => .{ .unconfirmed = self.text.slice() },
    } };
}

pub fn stop(self: *const Self) view.StopOutcome {
    return switch (self.outcome) {
        .accepted => .stopped,
        .failed => .{ .failed = self.text.slice() },
        .unconfirmed => .{ .unconfirmed = self.text.slice() },
    };
}

fn recorded(sent: anytype, handle: []const u8) Self {
    var reply: Self = .{};
    reply.record(sent, handle) catch {};
    return reply;
}

test "a captured request is unconfirmed until the Host answers it" {
    const Sent = client.Stepped(client.MutationSendError, protocol_reply.MutationReply);
    var context: protocol_reply.MutationIdentity = .{ .kind = .configure };
    context.session.set("n3w5es") catch unreachable;
    const target: protocol_reply.MutationTarget = .configure;
    const accepted: Sent = .{ .done = .{ .status = 200, .context = context, .target = target, .answer = .{ .result = .{ .accepted = .{ .configure = .{ .revision = 1, .created = true } } }, .replayed = false } } };
    var started: Self = .{};
    try started.record(accepted, "h1");
    try std.testing.expectEqual(.accepted, started.outcome);
    try std.testing.expectEqualStrings("n3w5es", &started.session);
    try std.testing.expectEqualStrings("h1", started.handle.slice());
    var code: protocol.Bounded(protocol.max_code_bytes) = .{};
    code.set("model_unsupported") catch unreachable;
    const rejected: Sent = .{ .done = .{ .status = 200, .context = context, .target = target, .answer = .{ .result = .{ .rejected = code }, .replayed = false } } };
    try std.testing.expectEqualStrings("model_unsupported", recorded(rejected, "h1").text.slice());
    const unread: Sent = .{ .done = .{ .status = 200, .context = context, .target = target, .answer = error.InvalidResponse } };
    var lost: Self = .{};
    try lost.record(unread, "h1");
    try std.testing.expectEqualStrings("h1", lost.text.slice());
    const unsent: Sent = .{ .failed = .{ .step = .connect, .err = error.FileNotFound } };
    try std.testing.expectEqualStrings("h1", recorded(unsent, "h1").text.slice());
    const uploaded: Sent = .{ .failed = .{ .step = .upload, .err = error.Cancelled } };
    try std.testing.expectEqualStrings("h1", recorded(uploaded, "h1").text.slice());
    try std.testing.expectEqualStrings("h1", recorded(uploaded, "h1").stop().unconfirmed);
    try std.testing.expect(recorded(accepted, "h1").stop() == .stopped);
    const fenced: Sent = .{ .done = .{ .status = 500, .context = context, .target = target, .answer = error.CanonicalStoreFailure } };
    var unknown: Self = .{};
    try std.testing.expectError(error.CanonicalStoreFailure, unknown.record(fenced, "h1"));
    try std.testing.expectEqualStrings("h1", unknown.text.slice());
}
