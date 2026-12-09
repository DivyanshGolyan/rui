//! A press and drag over text: where it began, what it covers so far, and when a drag held at the
//! pane's edge scrolls next. The widget finds the text under the pointer; this core decides what the
//! person's gesture means.
const std = @import("std");

pub const edge_scroll_ms = 50;

/// The text under a cell, as byte offsets into the document: a point between characters, or the
/// character the cell shows.
pub const Spot = struct {
    start: u64,
    end: u64,

    pub fn point(at: u64) Spot {
        return .{ .start = at, .end = at };
    }
};

/// The text between two spots, whichever comes first.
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

/// Which edge of the pane a drag is held at; a held edge scrolls the pane every `edge_scroll_ms`.
pub const Edge = enum { none, up, down };

/// What a release ends the gesture as.
pub const Release = union(enum) {
    /// The pointer moved: copy what the drag covered.
    copy: Range,
    /// The pointer came up on the cell it went down on: a click at the press.
    click: Spot,
    /// The pointer came up elsewhere without dragging.
    none,
};

/// Where a held drag sits against the pane's edges and when its next edge scroll is due. Every
/// pane that scrolls under a drag keeps one, so the edge rows and the cadence have one owner.
pub const EdgeScroll = struct {
    edge: Edge = .none,
    /// When the next edge scroll is due; null while the drag is not at an edge.
    scroll_at: ?u64 = null,

    /// The drag reached row `row` of a pane `height` rows tall: the top row or above holds the
    /// top edge, the last row or below the bottom one. Staying at an edge keeps the cadence.
    pub fn held(self: *EdgeScroll, row: i32, height: u16, now_ms: u64) void {
        self.edge = if (row <= 0) .up else if (row >= @as(i32, height) - 1) .down else .none;
        if (self.edge == .none) self.scroll_at = null else if (self.scroll_at == null) self.scroll_at = now_ms + edge_scroll_ms;
    }

    /// The edge to scroll toward when a scroll is due by `now_ms`, scheduling the next one.
    pub fn due(self: *EdgeScroll, now_ms: u64) ?Edge {
        const at = self.scroll_at orelse return null;
        if (now_ms < at) return null;
        self.scroll_at = nextEdgeScroll(at, now_ms);
        return self.edge;
    }
};

/// The next edge scroll after one due at `due`: keep the cadence through ordinary wake jitter,
/// and start afresh after a missed interval.
pub fn nextEdgeScroll(due: u64, now_ms: u64) u64 {
    return if (now_ms - due < edge_scroll_ms) due + edge_scroll_ms else now_ms + edge_scroll_ms;
}

/// A gesture over a pane whose first shown row is a `View`; `View.order` compares two of them.
pub fn Drag(comptime View: type) type {
    return struct {
        const Self = @This();

        press: Cell,
        anchor: Spot,
        head: Spot,
        dragging: bool = false,
        edge_scroll: EdgeScroll = .{},
        /// The first row shown when `head` was last placed.
        view: View = .{},

        pub fn begin(at: Cell, spot: Spot) Self {
            return .{ .press = at, .anchor = spot, .head = spot };
        }

        /// The pointer moved to `at`, over `spot`, in a pane `height` rows tall showing `view`.
        /// False while it has not left the press cell: nothing changed.
        pub fn moved(self: *Self, at: Cell, spot: Spot, view: View, height: u16, now_ms: u64) bool {
            if (!self.dragging and at.row == self.press.row and at.col == self.press.col) return false;
            self.dragging = true;
            self.head = spot;
            self.view = view;
            self.edge_scroll.held(at.row, height, now_ms);
            return true;
        }

        /// The edge whose row the head should move to now that the pane shows `view`: the pane
        /// scrolled under a drag held at an edge. `.none` when the head stays.
        pub fn behind(self: Self, view: View) Edge {
            if (!self.dragging or View.order(self.view, view) == .eq) return .none;
            return self.edge_scroll.edge;
        }

        /// The pane drew `view`; `edge_spot` is the spot at the edge `behind` named, if any.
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
        /// What the case shows; read it when an expectation fails.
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
    // A wake that missed an interval starts the cadence afresh.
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
