const std = @import("std");
const view = @import("overview_view.zig");
const protocol_reply = @import("protocol_reply.zig");

bytes: [view.max_line_read_bytes]u8 = undefined,
result: enum { line, refused, unanswered } = .unanswered,
len: usize = 0,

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

pub fn firstLine(self: *const @This(), read: view.Read) view.FirstLine {
    return .{ .reference = read.reference, .admission = read.admission, .line = if (self.result == .line) self.bytes[0..self.len] else null, .unanswered = self.result == .unanswered };
}
