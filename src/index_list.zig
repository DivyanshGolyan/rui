const std = @import("std");

pub const Place = enum(u32) {
    none = 0,
    _,

    pub fn of(at: usize) Place {
        return @fromBackingInt(@intCast(at + 1));
    }

    pub fn index(self: Place) ?usize {
        return if (self == .none) null else @backingInt(self) - 1;
    }
};

pub const Link = struct { previous: Place = .none, next: Place = .none };

pub const Ends = struct { first: Place = .none, last: Place = .none };

pub fn Of(comptime Item: type, comptime linkOf: fn (*Item) *Link) type {
    return struct {
        pub fn contains(ends: Ends, items: []Item, index: usize) bool {
            return linkOf(&items[index]).previous != .none or ends.first == Place.of(index);
        }

        pub fn append(ends: *Ends, items: []Item, index: usize) void {
            insertBefore(ends, items, index, .none);
        }

        pub fn insertBefore(ends: *Ends, items: []Item, index: usize, before: Place) void {
            std.debug.assert(!contains(ends.*, items, index));
            const after = if (before.index()) |at| linkOf(&items[at]).previous else ends.last;
            linkOf(&items[index]).* = .{ .previous = after, .next = before };
            if (after.index()) |at| linkOf(&items[at]).next = .of(index) else ends.first = .of(index);
            if (before.index()) |at| linkOf(&items[at]).previous = .of(index) else ends.last = .of(index);
        }

        pub fn remove(ends: *Ends, items: []Item, index: usize) void {
            std.debug.assert(contains(ends.*, items, index));
            const link = linkOf(&items[index]);
            if (link.previous.index()) |at| linkOf(&items[at]).next = link.next else ends.first = link.next;
            if (link.next.index()) |at| linkOf(&items[at]).previous = link.previous else ends.last = link.previous;
            link.* = .{};
        }
    };
}

const TestItem = struct { link: Link = .{} };

fn testLink(item: *TestItem) *Link {
    return &item.link;
}

const TestList = Of(TestItem, testLink);

fn expectOrder(ends: Ends, items: []TestItem, expected: []const usize) !void {
    var forward = ends.first;
    for (expected) |index| {
        try std.testing.expectEqual(Place.of(index), forward);
        forward = items[index].link.next;
    }
    try std.testing.expectEqual(Place.none, forward);
    var backward = ends.last;
    var remaining = expected.len;
    while (remaining > 0) : (remaining -= 1) {
        try std.testing.expectEqual(Place.of(expected[remaining - 1]), backward);
        backward = items[expected[remaining - 1]].link.previous;
    }
    try std.testing.expectEqual(Place.none, backward);
    for (items, 0..) |_, index| {
        const listed = std.mem.indexOfScalar(usize, expected, index) != null;
        try std.testing.expectEqual(listed, TestList.contains(ends, items, index));
        if (!listed) try std.testing.expectEqual(Link{}, items[index].link);
    }
}

test "an index list keeps both directions and membership through every edit" {
    const Edit = union(enum) { append: usize, remove: usize, insert_before: struct { usize, ?usize } };
    const cases = [_]struct { name: []const u8, start: []const usize, edit: Edit, want: []const usize }{
        .{ .name = "append to empty", .start = &.{}, .edit = .{ .append = 2 }, .want = &.{2} },
        .{ .name = "append to one", .start = &.{2}, .edit = .{ .append = 0 }, .want = &.{ 2, 0 } },
        .{ .name = "remove the only", .start = &.{1}, .edit = .{ .remove = 1 }, .want = &.{} },
        .{ .name = "remove the head", .start = &.{ 3, 1, 2 }, .edit = .{ .remove = 3 }, .want = &.{ 1, 2 } },
        .{ .name = "remove the middle", .start = &.{ 3, 1, 2 }, .edit = .{ .remove = 1 }, .want = &.{ 3, 2 } },
        .{ .name = "remove the tail", .start = &.{ 3, 1, 2 }, .edit = .{ .remove = 2 }, .want = &.{ 3, 1 } },
        .{ .name = "insert before the head", .start = &.{ 3, 1 }, .edit = .{ .insert_before = .{ 0, 3 } }, .want = &.{ 0, 3, 1 } },
        .{ .name = "insert before the middle", .start = &.{ 3, 1, 2 }, .edit = .{ .insert_before = .{ 0, 1 } }, .want = &.{ 3, 0, 1, 2 } },
        .{ .name = "insert before none appends", .start = &.{3}, .edit = .{ .insert_before = .{ 0, null } }, .want = &.{ 3, 0 } },
        .{ .name = "reinsert after removal", .start = &.{ 3, 1, 2 }, .edit = .{ .append = 3 }, .want = &.{ 1, 2, 3 } },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var items: [5]TestItem = @splat(.{});
        var ends: Ends = .{};
        for (case.start) |index| TestList.append(&ends, &items, index);
        switch (case.edit) {
            .append => |index| {
                if (TestList.contains(ends, &items, index)) TestList.remove(&ends, &items, index);
                TestList.append(&ends, &items, index);
            },
            .remove => |index| TestList.remove(&ends, &items, index),
            .insert_before => |edit| TestList.insertBefore(&ends, &items, edit[0], if (edit[1]) |before| .of(before) else .none),
        }
        try expectOrder(ends, &items, case.want);
    }
}

test "zero bytes are an empty list with every item outside it" {
    var items: [3]TestItem = undefined;
    @memset(std.mem.asBytes(&items), 0);
    var ends: Ends = undefined;
    @memset(std.mem.asBytes(&ends), 0);
    try expectOrder(ends, &items, &.{});
    TestList.append(&ends, &items, 2);
    try expectOrder(ends, &items, &.{2});
}
