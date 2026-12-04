//! The one rule for moving a saved connection within the settings document's `connections` list.
//! The list's order is the Host's serving order, so a move is a swap with the neighbour.

const std = @import("std");

pub const Direction = enum { up, down };
pub const Outcome = enum {
    /// The entry swapped places with its neighbour.
    moved,
    /// The entry is already first (moving up) or last (moving down).
    edge,
    /// The document does not list a connection of that name.
    absent,
};

pub fn move(list: *std.json.Array, name: []const u8, direction: Direction) Outcome {
    const at = indexOf(list.items, name) orelse return .absent;
    const to = switch (direction) {
        .up => if (at == 0) return .edge else at - 1,
        .down => if (at + 1 == list.items.len) return .edge else at + 1,
    };
    std.mem.swap(std.json.Value, &list.items[at], &list.items[to]);
    return .moved;
}

pub fn indexOf(items: []const std.json.Value, name: []const u8) ?usize {
    for (items, 0..) |item, at| {
        if (item != .object) continue;
        const found = item.object.get("name") orelse continue;
        if (found == .string and std.mem.eql(u8, found.string, name)) return at;
    }
    return null;
}

fn names(gpa: std.mem.Allocator, list: std.json.Array) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    for (list.items) |item| {
        if (out.written().len > 0) try out.writer.writeByte(' ');
        try out.writer.writeAll(item.object.get("name").?.string);
    }
    return out.written();
}

test "moving a saved connection swaps it with its neighbour, over every position and direction" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const Case = struct { name: []const u8, direction: Direction, outcome: Outcome, after: []const u8 };
    const cases = [_]Case{
        .{ .name = "a", .direction = .up, .outcome = .edge, .after = "a b c" },
        .{ .name = "a", .direction = .down, .outcome = .moved, .after = "b a c" },
        .{ .name = "b", .direction = .up, .outcome = .moved, .after = "b a c" },
        .{ .name = "b", .direction = .down, .outcome = .moved, .after = "a c b" },
        .{ .name = "c", .direction = .up, .outcome = .moved, .after = "a c b" },
        .{ .name = "c", .direction = .down, .outcome = .edge, .after = "a b c" },
        .{ .name = "zed", .direction = .up, .outcome = .absent, .after = "a b c" },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSliceLeaky(std.json.Value, gpa, "[{\"name\":\"a\"},{\"name\":\"b\"},{\"name\":\"c\"}]", .{});
        try std.testing.expectEqual(case.outcome, move(&parsed.array, case.name, case.direction));
        try std.testing.expectEqualStrings(case.after, try names(gpa, parsed.array));
    }
}

test "moving in a list with no entries, or one entry, never moves" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var none = try std.json.parseFromSliceLeaky(std.json.Value, gpa, "[]", .{});
    try std.testing.expectEqual(Outcome.absent, move(&none.array, "a", .up));
    var one = try std.json.parseFromSliceLeaky(std.json.Value, gpa, "[{\"name\":\"a\"}]", .{});
    try std.testing.expectEqual(Outcome.edge, move(&one.array, "a", .up));
    try std.testing.expectEqual(Outcome.edge, move(&one.array, "a", .down));
}
