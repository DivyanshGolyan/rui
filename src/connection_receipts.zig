const std = @import("std");
const ConnectionFailure = @import("host_start.zig").ConnectionFailure;

const Self = @This();

failures: std.ArrayList(ConnectionFailure) = .empty,
reserved: usize = 0,

pub const Reservation = enum(u1) { _ };

pub fn reserve(self: *Self, gpa: std.mem.Allocator) !Reservation {
    try self.failures.ensureUnusedCapacity(gpa, self.reserved + 1);
    self.reserved += 1;
    return @fromBackingInt(@intCast(0));
}

pub fn record(self: *Self, reservation: Reservation, failure: ConnectionFailure) void {
    self.release(reservation);
    self.failures.appendAssumeCapacity(failure);
}

pub fn release(self: *Self, _: Reservation) void {
    self.reserved -= 1;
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

test "receipts hold one slot per outstanding reservation in any order of record and release" {
    const Step = union(enum) { reserve, record: usize, release: usize };
    const cases = [_]struct { name: []const u8, steps: []const Step, written: usize }{
        .{ .name = "one reservation recorded", .steps = &.{ .reserve, .{ .record = 0 } }, .written = 1 },
        .{ .name = "one reservation released", .steps = &.{ .reserve, .{ .release = 0 } }, .written = 0 },
        .{ .name = "two outstanding, both recorded", .steps = &.{ .reserve, .reserve, .{ .record = 0 }, .{ .record = 1 } }, .written = 2 },
        .{ .name = "two outstanding, recorded in reverse", .steps = &.{ .reserve, .reserve, .{ .record = 1 }, .{ .record = 0 } }, .written = 2 },
        .{ .name = "two outstanding, one released then one recorded", .steps = &.{ .reserve, .reserve, .{ .release = 0 }, .{ .record = 1 } }, .written = 1 },
        .{ .name = "three outstanding, all recorded", .steps = &.{ .reserve, .reserve, .reserve, .{ .record = 0 }, .{ .record = 1 }, .{ .record = 2 } }, .written = 3 },
        .{ .name = "three outstanding after a recorded one", .steps = &.{ .reserve, .{ .record = 0 }, .reserve, .reserve, .reserve, .{ .record = 1 }, .{ .record = 2 }, .{ .record = 3 } }, .written = 4 },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var receipts: Self = .{};
        defer receipts.deinit(std.testing.allocator);
        var held: [8]Reservation = undefined;
        var count: usize = 0;
        for (case.steps) |step| {
            switch (step) {
                .reserve => {
                    held[count] = try receipts.reserve(std.testing.allocator);
                    count += 1;
                },
                .record => |index| receipts.record(held[index], .{ .cause = error.AccessDenied }),
                .release => |index| receipts.release(held[index]),
            }
            try std.testing.expect(receipts.failures.capacity - receipts.failures.items.len >= receipts.reserved);
        }
        try std.testing.expectEqual(@as(usize, 0), receipts.reserved);
        try std.testing.expectEqual(case.written, receipts.failures.items.len);
        try std.testing.expectEqual(case.written != 0, receipts.any());
    }
}

test "a recorded receipt is written once per failed save" {
    var receipts: Self = .{};
    defer receipts.deinit(std.testing.allocator);
    receipts.record(try receipts.reserve(std.testing.allocator), .{ .cause = error.AccessDenied });
    var bytes: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try receipts.write(&writer);
    try std.testing.expectEqualStrings("Connection not saved (AccessDenied)\n", writer.buffered());
}
