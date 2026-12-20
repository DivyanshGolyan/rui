const std = @import("std");

pub const Key = enum { left, right, up, down, escape, zoom_in, zoom_out };
pub const Shown = enum { draft, history };
pub const Effect = enum { previous, next, close, redraw, none };

pub const Viewer = struct {
    at: ?usize = null,

    pub fn open(at: usize) Viewer {
        return .{ .at = at };
    }

    pub fn apply(self: *Viewer, count: usize, effect: Effect) ?usize {
        const at = self.shown(count) orelse return null;
        self.at = switch (effect) {
            .previous => at -| 1,
            .next => @min(at + 1, count - 1),
            .close => null,
            .redraw, .none => at,
        };
        return if (self.at != at) self.at else null;
    }

    pub fn shown(self: *const Viewer, count: usize) ?usize {
        const at = self.at orelse return null;
        return if (at < count) at else null;
    }

    pub fn settle(self: *Viewer, count: usize) void {
        self.at = self.shown(count);
    }
};

const Point = struct { x: f64 = 0, y: f64 = 0 };
fn number(n: anytype) f64 {
    return @floatFromInt(n);
}

const Extent = struct { start: u16, length: u16, cells: u16 };
const Axis = struct {
    pixels: u16,
    fit_cells: f64,
    room: u16,
    inset: u16,

    fn span(axis: Axis, scale: f64) f64 {
        return @min(1, number(axis.room) / (axis.fit_cells * scale));
    }

    fn clamp(axis: Axis, center: f64, scale: f64) f64 {
        const radius = axis.span(scale) / 2;
        return std.math.clamp(center, radius, 1 - radius);
    }

    fn offset(axis: Axis, pos: i16) f64 {
        return (number(pos) + 0.5 - number(axis.inset) - number(axis.room) / 2) / axis.fit_cells;
    }

    fn crop(axis: Axis, center: f64, scale: f64) Extent {
        const pixels = axis.pixels;
        const length: u16 = @intFromFloat(@max(1, @round(number(pixels) * axis.span(scale))));
        const start = @round(center * number(pixels) - number(length) / 2);
        return .{
            .start = @intFromFloat(std.math.clamp(start, 0, number(pixels - length))),
            .length = length,
            .cells = @intFromFloat(@min(number(axis.room), @ceil(axis.fit_cells * scale))),
        };
    }
};

pub const Geometry = struct { x: Axis, y: Axis };
pub const Gesture = enum { zoom_in, zoom_out, toggle, grab, drag, release };

pub const Viewport = struct {
    ticks: u8 = 0,
    center: Point = .{ .x = 0.5, .y = 0.5 },
    drawn: ?Geometry = null,
    drag: ?Point = null,

    pub fn cancelDrag(self: *Viewport) void {
        self.drag = null;
    }

    pub fn scale(self: Viewport) f64 {
        return @exp2(number(self.ticks) / 8);
    }

    pub fn crop(self: *Viewport, g: Geometry) ?struct { x: Extent, y: Extent } {
        if (!std.meta.eql(self.drawn, @as(?Geometry, g))) self.cancelDrag();
        self.drawn = g;
        if (self.ticks == 0) return null;
        self.move(.{});
        return .{ .x = g.x.crop(self.center.x, self.scale()), .y = g.y.crop(self.center.y, self.scale()) };
    }

    fn move(self: *Viewport, delta: Point) void {
        const g = self.drawn.?;
        self.center.x = g.x.clamp(self.center.x + delta.x, self.scale());
        self.center.y = g.y.clamp(self.center.y + delta.y, self.scale());
    }

    fn zoom(self: *Viewport, ticks: u8, anchor: Point) Effect {
        if (self.drawn == null or self.ticks == ticks) return .none;
        const before = self.scale();
        self.ticks = ticks;
        self.cancelDrag();
        const delta = 1 / before - 1 / self.scale();
        self.move(.{ .x = anchor.x * delta, .y = anchor.y * delta });
        return .redraw;
    }

    pub fn key(self: *Viewport, shown: Shown, action: Key) Effect {
        switch (action) {
            .escape => return if (self.ticks == 0) .close else self.zoom(0, .{}),
            .zoom_in => return self.zoom(@min(16, self.ticks + 4), .{}),
            .zoom_out => return self.zoom(self.ticks -| 4, .{}),
            .left, .right, .up, .down => {},
        }
        if (self.ticks == 0) return if (shown == .history) .none else switch (action) {
            .left => .previous,
            .right => .next,
            else => .none,
        };
        const g = self.drawn.?;
        const dx = g.x.span(self.scale()) / 8;
        const dy = g.y.span(self.scale()) / 8;
        self.move(switch (action) {
            .left => .{ .x = -dx },
            .right => .{ .x = dx },
            .up => .{ .y = -dy },
            .down => .{ .y = dy },
            else => unreachable,
        });
        return .redraw;
    }

    pub fn pointer(self: *Viewport, gesture: Gesture, col: i16, row: i16) Effect {
        const g = self.drawn orelse return .none;
        const at: Point = .{ .x = g.x.offset(col), .y = g.y.offset(row) };
        if (gesture == .drag) {
            const from = self.drag orelse return .none;
            self.move(.{ .x = (from.x - at.x) / self.scale(), .y = (from.y - at.y) / self.scale() });
            self.drag = at;
            return .redraw;
        }
        self.cancelDrag();
        if (col < g.x.inset or row < g.y.inset or col >= g.x.inset + g.x.room or row >= g.y.inset + g.y.room) return .none;
        switch (gesture) {
            .zoom_in => return self.zoom(@min(16, self.ticks + 1), at),
            .zoom_out => return self.zoom(self.ticks -| 1, at),
            .toggle => return self.zoom(if (self.ticks == 0) 8 else 0, at),
            .grab => if (self.ticks != 0) {
                self.drag = at;
            },
            .release => {},
            .drag => unreachable,
        }
        return .none;
    }
};

const square: Geometry = .{
    .x = .{ .room = 100, .fit_cells = 100, .pixels = 1000, .inset = 3 },
    .y = .{ .room = 50, .fit_cells = 50, .pixels = 1000, .inset = 2 },
};

test "image viewer browses drafts at fit and never steps at a pan boundary" {
    var viewer: Viewer = .{ .at = 1 };
    var viewport: Viewport = .{};
    for (0..3) |_| _ = viewer.apply(3, viewport.key(.draft, .right));
    try std.testing.expectEqual(2, viewer.shown(3).?);
    try std.testing.expectEqual(.none, viewport.key(.history, .left));
    _ = viewport.crop(square);
    for (0..8) |_| _ = viewport.key(.draft, .zoom_in);
    try std.testing.expectEqual(4.0, viewport.scale());
    for (0..32) |_| _ = viewer.apply(3, viewport.key(.draft, .left));
    try std.testing.expectEqual(2, viewer.shown(3).?);
    try std.testing.expectEqual(0, viewport.crop(square).?.x.start);
    try std.testing.expectEqual(.redraw, viewport.key(.draft, .escape));
    try std.testing.expectEqual(1.0, viewport.scale());
    for (0..4) |_| _ = viewer.apply(3, viewport.key(.draft, .left));
    try std.testing.expectEqual(0, viewer.shown(3).?);
    _ = viewer.apply(3, viewport.key(.draft, .escape));
    try std.testing.expectEqual(null, viewer.shown(3));
}

test "image viewer anchors eight wheel reports at the pointer and clamps crops after resize" {
    var viewport: Viewport = .{};
    _ = viewport.crop(square);
    for (0..8) |_| _ = viewport.pointer(.zoom_in, 78, 14);
    const clip = viewport.crop(square).?;
    try std.testing.expectEqual(100, clip.x.cells);
    try std.testing.expectEqual(50, clip.y.cells);
    try std.testing.expectEqual(500, clip.x.length);
    try std.testing.expectEqual(500, clip.y.length);
    try std.testing.expect(@abs(number(clip.x.start) + 0.755 * 500 - 755) <= 0.51);
    try std.testing.expectEqual(125, clip.y.start);
    _ = viewport.pointer(.grab, 78, 14);
    const wide = viewport.crop(.{
        .x = .{ .room = 200, .fit_cells = 40, .pixels = 1000, .inset = 3 },
        .y = .{ .room = 20, .fit_cells = 20, .pixels = 1000, .inset = 2 },
    }).?;
    try std.testing.expectEqual(null, viewport.drag);
    try std.testing.expectEqual(0, wide.x.start);
    try std.testing.expectEqual(1000, wide.x.length);
    try std.testing.expectEqual(80, wide.x.cells);
    for (0..20) |_| _ = viewport.key(.history, .down);
    try std.testing.expectEqual(500, viewport.crop(square).?.y.start);
    for (0..12) |_| _ = viewport.pointer(.zoom_out, 78, 14);
    try std.testing.expectEqual(null, viewport.crop(square));
    _ = viewport.pointer(.toggle, 78, 14);
    try std.testing.expectEqual(clip, viewport.crop(square).?);
}
