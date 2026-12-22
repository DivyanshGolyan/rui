const std = @import("std");
const secrets = @import("secret_value.zig");
const Response = @This();

pub const max_body = 2 * 1024 * 1024;

status: u16,
body: []u8,
etag: ?[]u8 = null,
link: ?[]u8 = null,
redirected_repo: ?[]u8 = null,
retry_after: ?[]u8 = null,
rate_remaining: ?[]u8 = null,
rate_reset: ?[]u8 = null,

pub fn reply(self: Response) @import("github_reply.zig").Reply {
    return .{ .status = self.status, .retry_after = self.retry_after, .rate_remaining = self.rate_remaining, .rate_reset = self.rate_reset };
}

pub fn deinit(self: *Response, allocator: std.mem.Allocator) void {
    secrets.wipeAndFree(allocator, self.body, .fromByteUnits(@alignOf(u8)), @returnAddress());
    inline for (.{ "etag", "link", "redirected_repo", "retry_after", "rate_remaining", "rate_reset" }) |field| {
        if (@field(self, field)) |value| {
            secrets.wipeAndFree(allocator, value, .fromByteUnits(@alignOf(u8)), @returnAddress());
        }
    }
    self.* = undefined;
}
