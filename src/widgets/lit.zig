//! How a list row is lit, as plain values: every list and picker asks `row` and paints the look it returns, so the row
//! Enter acts on, hover and a cursor kept while the keyboard is elsewhere read the same on every screen (DESIGN.md 5).
//! It lives under widgets/ because widgets may import only std, vaxis and widgets/ files.

/// Where a row stands relative to the keyboard cursor. `enter` is the row Enter would act on now, including while a
/// filter above the list has the keyboard; `kept` is a cursor the list keeps while the keyboard is elsewhere.
pub const Cursor = enum { none, kept, enter };

/// What a row is. An inert row (a heading, a gap, an unselectable field) is never lit and is never the cursor.
/// `current` says the row holds the value in force now; it shows only as the mark and never lights the row.
pub const Row = union(enum) {
    inert,
    live: struct { cursor: Cursor = .none, hovered: bool = false, current: bool = false },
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

/// The glyph for a row's mark column, one cell wide: ✓ (ASCII +) on the current value, a space on every other row,
/// so every picker draws its current value in the same column and in the same quiet ink over the row's own tint.
pub fn mark(facts: Row, unicode: bool) []const u8 {
    const current = switch (facts) {
        .inert => false,
        .live => |live| live.current,
    };
    if (!current) return " ";
    return if (unicode) "✓" else "+";
}

/// A control is a tab, +, Allow once / Deny, a footer chip or a panel button. Its keyboard cursor is an underline, the
/// open one (`active`) or an armed drop is bold with strong ink, and only a drop or the pointer tints it. The cursor
/// never tints a control: the selection tint belongs to list rows.
pub const Control = struct { cursor: bool = false, active: bool = false, hovered: bool = false, drop: enum { none, near, armed } = .none };
pub const ControlLook = struct { underline: bool, emphasis: bool, tint: enum { none, hover, selection } };

pub fn control(facts: Control) ControlLook {
    return .{
        .underline = facts.cursor,
        .emphasis = facts.active or facts.drop == .armed,
        .tint = switch (facts.drop) {
            .armed => .selection,
            .near => .hover,
            .none => if (facts.hovered) .hover else .none,
        },
    };
}

test "SUI-247 a control shows the keyboard with an underline, the open one in bold, and is never tinted by the cursor" {
    const std = @import("std");
    const Case = struct { facts: Control, look: ControlLook };
    const cases = [_]Case{
        .{ .facts = .{}, .look = .{ .underline = false, .emphasis = false, .tint = .none } },
        .{ .facts = .{ .drop = .near }, .look = .{ .underline = false, .emphasis = false, .tint = .hover } },
        .{ .facts = .{ .drop = .armed }, .look = .{ .underline = false, .emphasis = true, .tint = .selection } },
        .{ .facts = .{ .hovered = true }, .look = .{ .underline = false, .emphasis = false, .tint = .hover } },
        .{ .facts = .{ .hovered = true, .drop = .near }, .look = .{ .underline = false, .emphasis = false, .tint = .hover } },
        .{ .facts = .{ .hovered = true, .drop = .armed }, .look = .{ .underline = false, .emphasis = true, .tint = .selection } },
        .{ .facts = .{ .active = true }, .look = .{ .underline = false, .emphasis = true, .tint = .none } },
        .{ .facts = .{ .active = true, .drop = .near }, .look = .{ .underline = false, .emphasis = true, .tint = .hover } },
        .{ .facts = .{ .active = true, .drop = .armed }, .look = .{ .underline = false, .emphasis = true, .tint = .selection } },
        .{ .facts = .{ .active = true, .hovered = true }, .look = .{ .underline = false, .emphasis = true, .tint = .hover } },
        .{ .facts = .{ .active = true, .hovered = true, .drop = .near }, .look = .{ .underline = false, .emphasis = true, .tint = .hover } },
        .{ .facts = .{ .active = true, .hovered = true, .drop = .armed }, .look = .{ .underline = false, .emphasis = true, .tint = .selection } },
        .{ .facts = .{ .cursor = true }, .look = .{ .underline = true, .emphasis = false, .tint = .none } },
        .{ .facts = .{ .cursor = true, .drop = .near }, .look = .{ .underline = true, .emphasis = false, .tint = .hover } },
        .{ .facts = .{ .cursor = true, .drop = .armed }, .look = .{ .underline = true, .emphasis = true, .tint = .selection } },
        .{ .facts = .{ .cursor = true, .hovered = true }, .look = .{ .underline = true, .emphasis = false, .tint = .hover } },
        .{ .facts = .{ .cursor = true, .hovered = true, .drop = .near }, .look = .{ .underline = true, .emphasis = false, .tint = .hover } },
        .{ .facts = .{ .cursor = true, .hovered = true, .drop = .armed }, .look = .{ .underline = true, .emphasis = true, .tint = .selection } },
        .{ .facts = .{ .cursor = true, .active = true }, .look = .{ .underline = true, .emphasis = true, .tint = .none } },
        .{ .facts = .{ .cursor = true, .active = true, .drop = .near }, .look = .{ .underline = true, .emphasis = true, .tint = .hover } },
        .{ .facts = .{ .cursor = true, .active = true, .drop = .armed }, .look = .{ .underline = true, .emphasis = true, .tint = .selection } },
        .{ .facts = .{ .cursor = true, .active = true, .hovered = true }, .look = .{ .underline = true, .emphasis = true, .tint = .hover } },
        .{ .facts = .{ .cursor = true, .active = true, .hovered = true, .drop = .near }, .look = .{ .underline = true, .emphasis = true, .tint = .hover } },
        .{ .facts = .{ .cursor = true, .active = true, .hovered = true, .drop = .armed }, .look = .{ .underline = true, .emphasis = true, .tint = .selection } },
    };
    // Every combination of the four facts is listed once: 2 cursor × 2 active × 2 hovered × 3 drop states.
    try std.testing.expectEqual(2 * 2 * 2 * std.enums.values(@FieldType(Control, "drop")).len, cases.len);
    for (cases) |case| try std.testing.expectEqual(case.look, control(case.facts));
}

test "SUI-246 a row is lit by the cursor Enter acts on, then hover, then a kept cursor, an inert row never, and the current value only marked" {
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
    for (cases) |case| {
        try std.testing.expectEqual(case.look, row(case.facts));
        try std.testing.expectEqualStrings(" ", mark(case.facts, true));
        // The current value is marked, never lit: the same facts with `current` give the same look and a ✓.
        if (case.facts == .live) {
            var current = case.facts;
            current.live.current = true;
            try std.testing.expectEqual(case.look, row(current));
            try std.testing.expectEqualStrings("✓", mark(current, true));
            try std.testing.expectEqualStrings("+", mark(current, false));
        }
    }
}
