const std = @import("std");
const ConnectionFailure = @import("host_start.zig").ConnectionFailure;

const Self = @This();

failures: std.ArrayList(ConnectionFailure) = .empty,

pub fn reserve(self: *Self, gpa: std.mem.Allocator) !void {
    try self.failures.ensureUnusedCapacity(gpa, 1);
}

pub fn record(self: *Self, failure: ConnectionFailure) void {
    self.failures.appendAssumeCapacity(failure);
}

pub fn any(self: *const Self) bool {
    return self.failures.items.len != 0;
}

pub fn write(self: *const Self, writer: *std.Io.Writer) !void {
    for (self.failures.items) |*failure| try failure.writeReport(writer);
}

pub fn deinit(self: *Self, gpa: std.mem.Allocator) void {
    self.failures.deinit(gpa);
}

test "a reserved receipt is recorded and written once per failed save" {
    var receipts: Self = .{};
    defer receipts.deinit(std.testing.allocator);
    try std.testing.expect(!receipts.any());
    try receipts.reserve(std.testing.allocator);
    receipts.record(.{ .cause = error.AccessDenied });
    try std.testing.expect(receipts.any());
    var bytes: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try receipts.write(&writer);
    try std.testing.expectEqualStrings("Connection not saved (AccessDenied)\n", writer.buffered());
}
