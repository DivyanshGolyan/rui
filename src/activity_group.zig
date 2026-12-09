const std = @import("std");

pub const OpenGroup = struct {
    operation: ?u64 = null,

    pub fn clicked(self: OpenGroup, operation: u64) OpenGroup {
        return .{ .operation = if (self.operation == operation) null else operation };
    }

    pub fn shows(self: OpenGroup, operation: u64) bool {
        return self.operation == operation;
    }
};

test "activity_group: a click opens a closed or other group and closes the open one, and only the open batch shows" {
    const Case = struct { open: ?u64, click: u64, next: ?u64 };
    const cases = [_]Case{
        .{ .open = null, .click = 7, .next = 7 },
        .{ .open = 7, .click = 7, .next = null },
        .{ .open = 7, .click = 8, .next = 8 },
        .{ .open = 8, .click = 7, .next = 7 },
    };
    for (cases) |case| {
        const next = (OpenGroup{ .operation = case.open }).clicked(case.click);
        try std.testing.expectEqual(case.next, next.operation);
        for ([_]u64{ 7, 8, 9 }) |tail| try std.testing.expectEqual(case.next != null and case.next.? == tail, next.shows(tail));
    }
}
