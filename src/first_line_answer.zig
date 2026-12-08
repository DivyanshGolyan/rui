//! One first-line read as the worker received it: the bytes the Host sent, or why it sent none. Fetched data the
//! screen hands to overview_view as a FirstLine event, never a person's choice.
const std = @import("std");
const view = @import("overview_view.zig");
const protocol_reply = @import("protocol_reply.zig");

bytes: [view.max_line_read_bytes]u8 = undefined,
result: enum { line, refused, unanswered } = .unanswered,
len: usize = 0,

/// Keeps the Host's reply; the line's text is already in `bytes`. A Store failure ends the whole read.
pub fn record(self: *@This(), reply: protocol_reply.ActivityPrefixReply) error{CanonicalStoreFailure}!void {
    switch (reply) {
        .line => |text| {
            self.result = .line;
            self.len = text.len;
        },
        .failure => |failure| switch (failure.err()) {
            error.HostInvocationFailed => self.result = .refused,
            error.CanonicalStoreFailure => |err| return err,
        },
    }
}

/// The event overview_view takes for this read.
pub fn firstLine(self: *const @This(), read: view.Read) view.FirstLine {
    return .{ .reference = read.reference, .admission = read.admission, .line = if (self.result == .line) self.bytes[0..self.len] else null, .unanswered = self.result == .unanswered };
}
