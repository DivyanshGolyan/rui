//! Where a drawn widget landed on the screen: measured geometry the terminal host keeps beside its
//! focus order, so a click can name the control under it.
const vxfw = @import("vaxis").vxfw;

pub const Rect = struct {
    row: i32,
    col: i32,
    width: i32,
    height: i32,

    pub fn contains(self: Rect, row: i32, col: i32) bool {
        return row >= self.row and row < self.row + self.height and col >= self.col and col < self.col + self.width;
    }
};

/// The visible part of `target` in the drawn `surface`, clipped by every ancestor; null when it is
/// not drawn or wholly clipped.
pub fn find(surface: vxfw.Surface, target: vxfw.Widget) ?Rect {
    return clipped(surface, target, 0, 0, .{ .row = 0, .col = 0, .width = surface.size.width, .height = surface.size.height });
}

fn clipped(surface: vxfw.Surface, target: vxfw.Widget, row: i32, col: i32, clip: Rect) ?Rect {
    const top = @max(row, clip.row);
    const left = @max(col, clip.col);
    const bottom = @min(row + surface.size.height, clip.row + clip.height);
    const right = @min(col + surface.size.width, clip.col + clip.width);
    if (bottom <= top or right <= left) return null;
    const rect: Rect = .{ .row = top, .col = left, .width = right - left, .height = bottom - top };
    if (surface.widget.eql(target)) return rect;
    for (surface.children) |child| {
        if (clipped(child.surface, target, row + child.origin.row, col + child.origin.col, rect)) |found| return found;
    }
    return null;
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
