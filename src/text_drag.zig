const std = @import("std");

pub const edge_scroll_ms = 50;

pub const Field = struct {
    table: u64,
    fingerprint: u64,
    row: u16,
    column: u16,
    handle: enum { text, rows, columns } = .text,
};

pub const Spot = struct {
    field: ?Field = null,
    start: u64,
    end: u64,

    pub fn point(at: u64) Spot {
        return .{ .start = at, .end = at };
    }
};

pub const Range = struct {
    from: u64,
    to: u64,

    pub fn of(anchor: Spot, head: Spot) Range {
        return .{ .from = @min(anchor.start, head.start), .to = @max(anchor.end, head.end) };
    }

    pub fn covers(self: Range, spot: Spot) bool {
        return if (spot.start == spot.end) self.from < spot.start and spot.start < self.to else spot.start < self.to and spot.end > self.from;
    }
};

pub const Cell = struct { row: i32, col: i32 };

pub const Edge = enum { none, up, down };

pub const Release = union(enum) {
    copy: Range,
    click: Spot,
    none,
};

pub const EdgeScroll = struct {
    edge: Edge = .none,
    scroll_at: ?u64 = null,

    pub fn held(self: *EdgeScroll, row: i32, height: u16, now_ms: u64) void {
        self.edge = if (row <= 0) .up else if (row >= @as(i32, height) - 1) .down else .none;
        if (self.edge == .none) self.scroll_at = null else if (self.scroll_at == null) self.scroll_at = now_ms + edge_scroll_ms;
    }

    pub fn due(self: *EdgeScroll, now_ms: u64) ?Edge {
        const at = self.scroll_at orelse return null;
        if (now_ms < at) return null;
        self.scroll_at = nextEdgeScroll(at, now_ms);
        return self.edge;
    }
};

pub fn nextEdgeScroll(due: u64, now_ms: u64) u64 {
    return if (now_ms - due < edge_scroll_ms) due + edge_scroll_ms else now_ms + edge_scroll_ms;
}

pub fn Drag(comptime View: type) type {
    return struct {
        const Self = @This();

        press: Cell,
        anchor: Spot,
        head: Spot,
        dragging: bool = false,
        column: i32 = 0,
        edge_scroll: EdgeScroll = .{},
        view: View = .{},

        pub fn begin(at: Cell, spot: Spot) Self {
            return .{ .press = at, .anchor = spot, .head = spot };
        }

        pub fn moved(self: *Self, at: Cell, spot: Spot, view: View, height: u16, now_ms: u64) bool {
            if (!self.dragging and at.row == self.press.row and at.col == self.press.col) return false;
            self.dragging = true;
            self.column = at.col;
            self.head = spot;
            self.view = view;
            self.edge_scroll.held(at.row, height, now_ms);
            return true;
        }

        pub fn behind(self: Self, view: View) Edge {
            if (!self.dragging or View.order(self.view, view) == .eq) return .none;
            return self.edge_scroll.edge;
        }

        pub fn drawn(self: *Self, view: View, edge_spot: ?Spot) void {
            if (edge_spot) |spot| self.head = spot;
            self.view = view;
        }

        pub fn covered(self: Self) Range {
            return .of(self.anchor, self.head);
        }

        pub fn release(self: Self, at: Cell) Release {
            if (self.dragging) return .{ .copy = self.covered() };
            if (at.row == self.press.row and at.col == self.press.col) return .{ .click = self.anchor };
            return .none;
        }
    };
}

const Position = @import("ViewportPosition.zig");
const Gesture = Drag(Position);

test "a drag over text decides edges, scrolls and what a release means" {
    const at: Cell = .{ .row = 2, .col = 3 };
    const start = Spot.point(10);
    const cases = [_]struct {
        name: []const u8,
        to: ?Cell,
        clock_ms: u64 = 0,
        held_edge: ?u64 = null,
        moved: bool = true,
        edge: Edge = .none,
        scroll_at: ?u64 = null,
        release: Cell = at,
        ends: Release,
    }{
        .{ .name = "click", .to = null, .moved = false, .ends = .{ .click = start } },
        .{ .name = "release elsewhere without a drag", .to = null, .moved = false, .release = .{ .row = 2, .col = 4 }, .ends = .none },
        .{ .name = "jitter on the press cell", .to = at, .moved = false, .ends = .{ .click = start } },
        .{ .name = "drag inside the pane", .to = .{ .row = 3, .col = 0 }, .ends = .{ .copy = .{ .from = 10, .to = 20 } } },
        .{ .name = "drag to the top edge", .to = .{ .row = 0, .col = 0 }, .clock_ms = 7, .edge = .up, .scroll_at = 7 + edge_scroll_ms, .ends = .{ .copy = .{ .from = 10, .to = 20 } } },
        .{ .name = "drag above the pane", .to = .{ .row = -1, .col = 0 }, .clock_ms = 7, .edge = .up, .scroll_at = 7 + edge_scroll_ms, .ends = .{ .copy = .{ .from = 10, .to = 20 } } },
        .{ .name = "drag to the bottom edge", .to = .{ .row = 4, .col = 0 }, .clock_ms = 7, .edge = .down, .scroll_at = 7 + edge_scroll_ms, .ends = .{ .copy = .{ .from = 10, .to = 20 } } },
        .{ .name = "staying at an edge keeps the cadence", .to = .{ .row = 4, .col = 1 }, .clock_ms = 30, .held_edge = 12, .edge = .down, .scroll_at = 12, .ends = .{ .copy = .{ .from = 10, .to = 20 } } },
        .{ .name = "leaving the edge stops scrolling", .to = .{ .row = 2, .col = 0 }, .held_edge = 12, .ends = .{ .copy = .{ .from = 10, .to = 20 } } },
    };
    for (cases) |case| {
        var gesture: Gesture = .begin(at, start);
        if (case.held_edge) |due| {
            gesture.dragging = true;
            gesture.edge_scroll.scroll_at = due;
        }
        if (case.to) |to| {
            const moved = gesture.moved(to, .{ .start = 19, .end = 20 }, .{ .offset = 1 }, 5, case.clock_ms);
            try std.testing.expectEqual(case.moved, moved);
        }
        if (case.moved) {
            try std.testing.expectEqual(case.edge, gesture.edge_scroll.edge);
            try std.testing.expectEqual(case.scroll_at, gesture.edge_scroll.scroll_at);
        }
        try std.testing.expectEqualDeep(case.ends, gesture.release(case.release));
    }
}

test "an edge scroll comes due on its cadence" {
    var gesture: Gesture = .begin(.{ .row = 2, .col = 0 }, .point(0));
    try std.testing.expectEqual(@as(?Edge, null), gesture.edge_scroll.due(100));
    _ = gesture.moved(.{ .row = 0, .col = 0 }, .point(0), .{}, 5, 100);
    try std.testing.expectEqual(@as(?Edge, null), gesture.edge_scroll.due(149));
    try std.testing.expectEqual(@as(?Edge, .up), gesture.edge_scroll.due(155));
    try std.testing.expectEqual(@as(?u64, 200), gesture.edge_scroll.scroll_at);
    try std.testing.expectEqual(@as(?Edge, .up), gesture.edge_scroll.due(400));
    try std.testing.expectEqual(@as(?u64, 450), gesture.edge_scroll.scroll_at);
}

test "the head follows the edge row only when the pane scrolled under a held edge" {
    var gesture: Gesture = .begin(.{ .row = 2, .col = 0 }, .point(5));
    try std.testing.expectEqual(Edge.none, gesture.behind(.{ .offset = 9 }));
    _ = gesture.moved(.{ .row = 4, .col = 0 }, .point(30), .{ .offset = 1 }, 5, 0);
    try std.testing.expectEqual(Edge.none, gesture.behind(.{ .offset = 1 }));
    try std.testing.expectEqual(Edge.down, gesture.behind(.{ .offset = 2 }));
    gesture.drawn(.{ .offset = 2 }, .point(40));
    try std.testing.expectEqual(@as(u64, 40), gesture.head.start);
    try std.testing.expectEqual(Edge.none, gesture.behind(.{ .offset = 2 }));
    _ = gesture.moved(.{ .row = 2, .col = 0 }, .point(35), .{ .offset = 2 }, 5, 0);
    try std.testing.expectEqual(Edge.none, gesture.behind(.{ .offset = 3 }));
}

test "a range covers the characters and points between its ends" {
    const range: Range = .of(.{ .start = 8, .end = 9 }, .point(4));
    try std.testing.expectEqual(Range{ .from = 4, .to = 9 }, range);
    try std.testing.expect(range.covers(.{ .start = 4, .end = 5 }));
    try std.testing.expect(range.covers(.point(6)));
    try std.testing.expect(!range.covers(.point(4)));
    try std.testing.expect(!range.covers(.{ .start = 9, .end = 10 }));
}
