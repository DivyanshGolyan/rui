const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;

pub const Etag = Bounded(512);

pub const Head = union(enum) { keep: ?Etag, refuse };

pub fn read(kept: ?Etag, fields: anytype) Head {
    var etag = kept;
    for (fields) |field| {
        if (!std.mem.eql(u8, field.name, "etag")) continue;
        if (etag != null) return .refuse;
        var bounded: Etag = .{};
        bounded.set(field.value) catch return .refuse;
        etag = bounded;
    }
    return .{ .keep = etag };
}

test "a catalog head keeps one bounded ETag, and a second or an oversized one refuses the response" {
    const Field = struct { name: []const u8, value: []const u8 };
    const longest: [512]u8 = @splat('x');
    const oversized: [513]u8 = @splat('x');
    var held: Etag = .{};
    try held.set("\"held\"");
    const Row = struct { kept: ?Etag, fields: []const Field, want: ?[]const u8, refused: bool = false, kept_none: bool = false };
    const rows = [_]Row{
        .{ .kept = null, .fields = &.{}, .want = null, .kept_none = true },
        .{ .kept = null, .fields = &.{.{ .name = "content-type", .value = "application/json" }}, .want = null, .kept_none = true },
        .{ .kept = null, .fields = &.{.{ .name = "etag", .value = "W/\"catalog\"" }}, .want = "W/\"catalog\"" },
        .{ .kept = null, .fields = &.{ .{ .name = "date", .value = "now" }, .{ .name = "etag", .value = "\"a\"" } }, .want = "\"a\"" },
        .{ .kept = null, .fields = &.{.{ .name = "etag", .value = "" }}, .want = "" },
        .{ .kept = null, .fields = &.{.{ .name = "etag", .value = &longest }}, .want = &longest },
        .{ .kept = null, .fields = &.{.{ .name = "ETag", .value = "\"case\"" }}, .want = null, .kept_none = true },
        .{ .kept = held, .fields = &.{}, .want = "\"held\"" },
        .{ .kept = held, .fields = &.{.{ .name = "date", .value = "now" }}, .want = "\"held\"" },
        .{ .kept = null, .fields = &.{.{ .name = "etag", .value = &oversized }}, .want = null, .refused = true },
        .{ .kept = null, .fields = &.{ .{ .name = "etag", .value = "\"a\"" }, .{ .name = "etag", .value = "\"b\"" } }, .want = null, .refused = true },
        .{ .kept = held, .fields = &.{.{ .name = "etag", .value = "\"a\"" }}, .want = null, .refused = true },
    };
    for (rows, 0..) |row, at| {
        errdefer std.debug.print("row {d}\n", .{at});
        switch (read(row.kept, row.fields)) {
            .refuse => try std.testing.expect(row.refused),
            .keep => |etag| {
                try std.testing.expect(!row.refused);
                if (row.kept_none) try std.testing.expectEqual(null, etag) else try std.testing.expectEqualStrings(row.want.?, etag.?.slice());
            },
        }
    }
}
