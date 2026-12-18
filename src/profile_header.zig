const std = @import("std");

pub const name = "X-Rui-Profile";

fn decimal(value: []const u8) ?u64 {
    if (value.len == 0 or value.len > 20) return null;
    for (value) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u64, value, 10) catch null;
}

pub const Request = struct {
    id: ?u64 = null,

    pub fn receive(self: *Request, value: []const u8) void {
        self.id = if (self.id != null) 0 else decimal(value) orelse 0;
    }

    pub fn authorized(self: Request, fd: std.posix.fd_t) u64 {
        const id = self.id orelse return 0;
        if (id == 0) return 0;
        _ = @import("host_identity.zig").peer(fd) catch return 0;
        return id;
    }
};

pub const Timing = struct {
    queue_ns: u64,
    handler_ns: u64,
    store_ns: u64,

    pub fn parse(headers: []const u8, id: u64) ?Timing {
        if (id == 0) return null;
        var lines = std.mem.splitSequence(u8, headers, "\r\n");
        var result: ?Timing = null;
        while (lines.next()) |line| {
            if (line.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(line[0..colon], name)) continue;
            if (result != null) return null;
            var fields = std.mem.splitScalar(u8, std.mem.trim(u8, line[colon + 1 ..], " \t"), ',');
            if ((decimal(fields.next() orelse return null) orelse return null) != id) return null;
            const timing: Timing = .{
                .queue_ns = decimal(fields.next() orelse return null) orelse return null,
                .handler_ns = decimal(fields.next() orelse return null) orelse return null,
                .store_ns = decimal(fields.next() orelse return null) orelse return null,
            };
            if (fields.next() != null or timing.store_ns > timing.handler_ns) return null;
            result = timing;
        }
        return result;
    }
};

test "profile headers require a unique matching attempt and bounded durations" {
    const good = "x-rui-profile: 19,20,30,12\r\n";
    try std.testing.expectEqual(Timing{ .queue_ns = 20, .handler_ns = 30, .store_ns = 12 }, Timing.parse(good, 19).?);
    try std.testing.expect(Timing.parse(good, 1) == null);
    for ([_][]const u8{ "", good ++ good, "X-Rui-Profile: 19,1,1,2", "X-Rui-Profile: 19,1,2", "X-Rui-Profile: 19,+1,2,1", "X-Rui-Profile: 19,18446744073709551616,1,0", "X-Rui-Profile: 19,1,2,1,0" }) |headers| try std.testing.expect(Timing.parse(headers, 19) == null);
    var request: Request = .{};
    request.receive("19");
    try std.testing.expectEqual(19, request.id.?);
    try std.testing.expectEqual(0, request.authorized(-1));
    request.receive("19");
    try std.testing.expectEqual(0, request.id.?);
}
