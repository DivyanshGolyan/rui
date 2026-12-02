//! How a list row is lit, as plain values: every list and picker asks `row` and paints the look it returns, so the row
//! Enter acts on, hover and a cursor kept while the keyboard is elsewhere read the same on every screen (DESIGN.md 5).
//! It lives under widgets/ because widgets may import only std, vaxis and widgets/ files.

/// Where a row stands relative to the keyboard cursor. `enter` is the row Enter would act on now, including while a
/// filter above the list has the keyboard; `kept` is a cursor the list keeps while the keyboard is elsewhere.
pub const Cursor = enum { none, kept, enter };

/// What a row is. An inert row (a heading, a gap, an unselectable field) is never lit and is never the cursor.
pub const Row = union(enum) {
    inert,
    live: struct { cursor: Cursor = .none, hovered: bool = false },
};

pub const Look = enum { plain, cursor, hover, kept };

pub fn row(facts: Row) Look {
    const live = switch (facts) {
        .inert => return .plain,
        .live => |live| live,
    };
    if (live.cursor == .enter) return .cursor;
    if (live.hovered) return .hover;
    if (live.cursor == .kept) return .kept;
    return .plain;
}

test "SUI-246 a row is lit by the cursor Enter acts on, then hover, then a kept cursor, and an inert row never" {
    const std = @import("std");
    const Case = struct { facts: Row, look: Look };
    const cases = [_]Case{
        .{ .facts = .inert, .look = .plain },
        .{ .facts = .{ .live = .{} }, .look = .plain },
        .{ .facts = .{ .live = .{ .hovered = true } }, .look = .hover },
        .{ .facts = .{ .live = .{ .cursor = .enter } }, .look = .cursor },
        .{ .facts = .{ .live = .{ .cursor = .enter, .hovered = true } }, .look = .cursor },
        .{ .facts = .{ .live = .{ .cursor = .kept } }, .look = .kept },
        .{ .facts = .{ .live = .{ .cursor = .kept, .hovered = true } }, .look = .hover },
    };
    // Every live combination is listed once, so a new Cursor value or fact fails here until it is given a look.
    try std.testing.expectEqual(1 + std.enums.values(Cursor).len * 2, cases.len);
    for (cases) |case| try std.testing.expectEqual(case.look, row(case.facts));
}
