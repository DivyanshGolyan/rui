const std = @import("std");
const client = @import("client.zig");
const protocol = @import("protocol.zig");
const protocol_reply = @import("protocol_reply.zig");
const view = @import("overview_view.zig");

const Self = @This();
const Code = protocol.Bounded(protocol.max_code_bytes);
const Handle = protocol.Bounded(protocol.max_key_bytes);

outcome: std.meta.Tag(view.MutationOutcome) = .failed,
session: view.Reference = undefined,
code: Code = .{},
handle: Handle = .{},

pub fn refused(code: []const u8) Self {
    return .{ .code = Code.from(code[0..@min(code.len, protocol.max_code_bytes)]) catch unreachable };
}

const Sent = client.Stepped(client.MutationSendError, protocol_reply.MutationReply);

pub fn record(self: *Self, sent: Sent, handle: []const u8) error{CanonicalStoreFailure}!void {
    const reply = switch (sent) {
        .failed => |failure| {
            const possible = if (failure.step) |step| step.mayHaveReachedHost() else false;
            self.* = .{ .outcome = if (possible) .unconfirmed else .not_sent, .handle = Handle.from(handle) catch unreachable };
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
    self.* = switch (answer.result) {
        .accepted => |accepted| .{ .outcome = switch (accepted) {
            .session_stop => |stop| if (stop.completion == .pending) .accepted else .completed,
            .session_archive => |archive| if (archive.completion == .pending) .accepted else .completed,
            .action_stop => |resolution| if (resolution == null) .accepted else .completed,
            else => .completed,
        } },
        .rejected => |code| .{ .code = code },
        .conflict => refused("conflict"),
    };
    if (answer.result == .accepted) {
        const session = reply.context.session.slice();
        const len = @typeInfo(view.Reference).array.len;
        if (session.len == len) self.session = session[0..len].*;
    }
    self.handle.set(handle) catch unreachable;
}

pub fn unconfirmed(handle: []const u8) Self {
    return .{ .outcome = .unconfirmed, .handle = Handle.from(handle) catch unreachable };
}

pub fn result(self: *const Self) view.MutationOutcome {
    return switch (self.outcome) {
        .completed => .completed,
        .accepted => .{ .accepted = self.handle.slice() },
        .failed => .{ .failed = self.code.slice() },
        .not_sent => .{ .not_sent = self.handle.slice() },
        .unconfirmed => .{ .unconfirmed = self.handle.slice() },
    };
}

test "a captured request distinguishes pre-upload failure from a lost reply and retains the handle" {
    var reply: Self = .{};
    for ([_]?client.Step{ null, .store, .endpoint, .connect }) |step| {
        try reply.record(.{ .failed = .{ .step = step, .err = error.Cancelled } }, "h1");
        try std.testing.expectEqualStrings("h1", reply.result().not_sent);
    }
    for ([_]client.Step{ .upload, .admission_response }) |step| {
        try reply.record(.{ .failed = .{ .step = step, .err = error.Cancelled } }, "h1");
        try std.testing.expectEqualStrings("h1", reply.result().unconfirmed);
    }
}

test "a captured request distinguishes a refusal from an unreadable reply and a Store failure" {
    var context: protocol_reply.MutationIdentity = .{ .kind = .session_pin };
    context.session.set("n3w5es") catch unreachable;
    const target: protocol_reply.MutationTarget = .{ .session_pin = .{ .pinned = true } };
    const accepted: Sent = .{ .done = .{ .status = 200, .context = context, .target = target, .answer = .{ .result = .{ .accepted = .{ .session_pin = .{ .pinned = true } } }, .replayed = false } } };
    var started: Self = .{};
    try started.record(accepted, "h1");
    try std.testing.expect(started.result() == .completed);
    try std.testing.expectEqualStrings("n3w5es", &started.session);
    try std.testing.expectEqualStrings("h1", started.handle.slice());
    const code = try Code.from("session_archived");
    const rejected: Sent = .{ .done = .{ .status = 200, .context = context, .target = target, .answer = .{ .result = .{ .rejected = code }, .replayed = false } } };
    try started.record(rejected, "h1");
    try std.testing.expectEqualStrings("session_archived", started.result().failed);
    const conflict: Sent = .{ .done = .{ .status = 409, .context = context, .target = target, .answer = .{ .result = .conflict, .replayed = false } } };
    try started.record(conflict, "h1");
    try std.testing.expectEqualStrings("conflict", started.result().failed);
    const unread: Sent = .{ .done = .{ .status = 200, .context = context, .target = target, .answer = error.InvalidResponse } };
    try started.record(unread, "h1");
    try std.testing.expectEqualStrings("h1", started.result().unconfirmed);
    const fenced: Sent = .{ .done = .{ .status = 500, .context = context, .target = target, .answer = error.CanonicalStoreFailure } };
    var unknown: Self = .{};
    try std.testing.expectError(error.CanonicalStoreFailure, unknown.record(fenced, "h1"));
    try std.testing.expectEqualStrings("h1", unknown.result().unconfirmed);
}
