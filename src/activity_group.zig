//! Which running batch the activity tail draws whole: the one transition a click takes, and the one test drawing asks.
const std = @import("std");

/// The open batch group, named by its operation. It closes by itself when the tail moves to another batch, because
/// `shows` answers yes only for that operation.
pub const OpenGroup = struct {
    operation: ?u64 = null,

    /// After a click on a call row of batch `operation`: a click on the open group closes it, any other click opens its group.
    pub fn clicked(self: OpenGroup, operation: u64) OpenGroup {
        return .{ .operation = if (self.operation == operation) null else operation };
    }

    /// Whether the batch of `operation` draws whole.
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
