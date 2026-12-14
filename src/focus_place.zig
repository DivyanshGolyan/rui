const vxfw = @import("vaxis").vxfw;

pub const Rect = struct {
    row: i32,
    col: i32,
    width: i32,
    height: i32,

    pub fn contains(self: Rect, row: i32, col: i32) bool {
        return row >= self.row and row < self.row + self.height and col >= self.col and col < self.col + self.width;
    }

    pub fn before(self: Rect, other: Rect) bool {
        return self.row < other.row or (self.row == other.row and self.col < other.col);
    }
};

pub const Request = struct {
    widget: vxfw.Widget,
    result: *?Rect,
};

pub fn find(surface: vxfw.Surface, target: vxfw.Widget) ?Rect {
    var result: ?Rect = null;
    const requests = [_]Request{.{ .widget = target, .result = &result }};
    resolve(surface, &requests);
    return result;
}

pub fn resolve(surface: vxfw.Surface, requests: []const Request) void {
    if (requests.len == 0) return;
    for (requests) |request| request.result.* = null;
    var remaining = requests.len;
    clipped(surface, requests, &remaining, 0, 0, .{ .row = 0, .col = 0, .width = surface.size.width, .height = surface.size.height });
}

fn clipped(surface: vxfw.Surface, requests: []const Request, remaining: *usize, row: i32, col: i32, clip: Rect) void {
    const top = @max(row, clip.row);
    const left = @max(col, clip.col);
    const bottom = @min(row + surface.size.height, clip.row + clip.height);
    const right = @min(col + surface.size.width, clip.col + clip.width);
    if (bottom <= top or right <= left) return;
    const rect: Rect = .{ .row = top, .col = left, .width = right - left, .height = bottom - top };
    for (requests) |request| {
        if (request.result.* != null or !surface.widget.eql(request.widget)) continue;
        request.result.* = rect;
        remaining.* -= 1;
    }
    for (surface.children) |child| {
        if (remaining.* == 0) return;
        clipped(child.surface, requests, remaining, row + child.origin.row, col + child.origin.col, rect);
    }
}

test "a rect holds the cells inside its edges only" {
    const std = @import("std");
    const rect: Rect = .{ .row = 2, .col = 3, .width = 4, .height = 2 };
    try std.testing.expect(rect.contains(2, 3));
    try std.testing.expect(rect.contains(3, 6));
    try std.testing.expect(!rect.contains(4, 3));
    try std.testing.expect(!rect.contains(2, 7));
    try std.testing.expect(!rect.contains(1, 3));
    try std.testing.expect(!rect.contains(2, 2));
}

test "a control's visible rect is clipped by every ancestor, and one drawn wholly outside them is not found" {
    const std = @import("std");
    const Fixture = struct {
        identity: u8 = 0,
        fn widget(self: *@This()) vxfw.Widget {
            return .{ .userdata = self, .drawFn = draw };
        }
        fn draw(raw: *anyopaque, ctx: vxfw.DrawContext) std.mem.Allocator.Error!vxfw.Surface {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return .{ .widget = self.widget(), .size = ctx.max.size(), .buffer = &.{}, .children = &.{} };
        }
    };
    var fixtures: [7]Fixture = @splat(.{});
    const leaf: vxfw.Size = .{ .width = 4, .height = 2 };
    var nested = [_]vxfw.SubSurface{
        .{ .origin = .{ .row = 1, .col = 4 }, .surface = .{ .widget = fixtures[2].widget(), .size = leaf, .buffer = &.{}, .children = &.{} } },
        .{ .origin = .{ .row = -3, .col = 1 }, .surface = .{ .widget = fixtures[3].widget(), .size = leaf, .buffer = &.{}, .children = &.{} } },
        .{ .origin = .{ .row = 1, .col = 1 }, .surface = .{ .widget = fixtures[4].widget(), .size = leaf, .buffer = &.{}, .children = &.{} } },
    };
    var children = [_]vxfw.SubSurface{
        .{ .origin = .{ .row = -1, .col = -1 }, .surface = .{ .widget = fixtures[1].widget(), .size = leaf, .buffer = &.{}, .children = &nested } },
        .{ .origin = .{ .row = 4, .col = 8 }, .surface = .{ .widget = fixtures[5].widget(), .size = .{ .width = 4, .height = 4 }, .buffer = &.{}, .children = &.{} } },
    };
    const screen: vxfw.Surface = .{ .widget = fixtures[0].widget(), .size = .{ .width = 10, .height = 6 }, .buffer = &.{}, .children = &children };
    const Row = struct { at: usize, want: ?Rect };
    const rows = [_]Row{
        .{ .at = 0, .want = .{ .row = 0, .col = 0, .width = 10, .height = 6 } },
        .{ .at = 1, .want = .{ .row = 0, .col = 0, .width = 3, .height = 1 } },
        .{ .at = 2, .want = null },
        .{ .at = 3, .want = null },
        .{ .at = 4, .want = .{ .row = 0, .col = 0, .width = 3, .height = 1 } },
        .{ .at = 5, .want = .{ .row = 4, .col = 8, .width = 2, .height = 2 } },
        .{ .at = 6, .want = null },
    };
    var results: [rows.len]?Rect = undefined;
    var requests: [rows.len]Request = undefined;
    for (rows, &requests, &results) |row, *request, *result| {
        request.* = .{ .widget = fixtures[row.at].widget(), .result = result };
    }
    resolve(screen, &requests);
    for (rows, results) |row, result| {
        try std.testing.expectEqual(row.want, result);
        try std.testing.expectEqual(row.want, find(screen, fixtures[row.at].widget()));
    }
    children[1].surface.widget = fixtures[4].widget();
    resolve(screen, &requests);
    try std.testing.expectEqual(rows[4].want, results[4]);
    try std.testing.expectEqual(null, results[5]);
}

test "drawn controls read top to bottom, then left to right" {
    const std = @import("std");
    const at = struct {
        fn rect(row: i32, col: i32) Rect {
            return .{ .row = row, .col = col, .width = 1, .height = 1 };
        }
    }.rect;
    const Row = struct { a: Rect, b: Rect, before: bool };
    const rows = [_]Row{
        .{ .a = at(0, 5), .b = at(1, 0), .before = true },
        .{ .a = at(1, 0), .b = at(0, 5), .before = false },
        .{ .a = at(2, 1), .b = at(2, 3), .before = true },
        .{ .a = at(2, 3), .b = at(2, 1), .before = false },
        .{ .a = at(2, 3), .b = at(2, 3), .before = false },
    };
    for (rows) |row| try std.testing.expectEqual(row.before, row.a.before(row.b));
}
