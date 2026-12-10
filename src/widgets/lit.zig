pub const Cursor = enum { none, kept, enter };

pub fn cursor(on: bool, keys_here: bool) Cursor {
    if (!on) return .none;
    return if (keys_here) .enter else .kept;
}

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

pub fn mark(facts: Row, unicode: bool) []const u8 {
    const current = switch (facts) {
        .inert => false,
        .live => |live| live.current,
    };
    if (!current) return " ";
    return if (unicode) "✓" else "+";
}

pub const Control = struct { cursor: Cursor = .none, active: bool = false, hovered: bool = false, drop: enum { none, near, armed } = .none };
pub const ControlLook = struct { underline: bool, emphasis: bool, tint: enum { none, hover, selection } };

pub fn control(facts: Control) ControlLook {
    return .{
        .underline = facts.cursor == .enter,
        .emphasis = facts.active or facts.drop == .armed,
        .tint = switch (facts.drop) {
            .armed => .selection,
            .near => .hover,
            .none => if (facts.hovered) .hover else .none,
        },
    };
}

test "SUI-247 a control shows the keyboard with an underline only while keys are there, the open one in bold, and is never tinted by the cursor" {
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
        .{ .facts = .{ .cursor = .enter }, .look = .{ .underline = true, .emphasis = false, .tint = .none } },
        .{ .facts = .{ .cursor = .enter, .drop = .near }, .look = .{ .underline = true, .emphasis = false, .tint = .hover } },
        .{ .facts = .{ .cursor = .enter, .drop = .armed }, .look = .{ .underline = true, .emphasis = true, .tint = .selection } },
        .{ .facts = .{ .cursor = .enter, .hovered = true }, .look = .{ .underline = true, .emphasis = false, .tint = .hover } },
        .{ .facts = .{ .cursor = .enter, .hovered = true, .drop = .near }, .look = .{ .underline = true, .emphasis = false, .tint = .hover } },
        .{ .facts = .{ .cursor = .enter, .hovered = true, .drop = .armed }, .look = .{ .underline = true, .emphasis = true, .tint = .selection } },
        .{ .facts = .{ .cursor = .enter, .active = true }, .look = .{ .underline = true, .emphasis = true, .tint = .none } },
        .{ .facts = .{ .cursor = .enter, .active = true, .drop = .near }, .look = .{ .underline = true, .emphasis = true, .tint = .hover } },
        .{ .facts = .{ .cursor = .enter, .active = true, .drop = .armed }, .look = .{ .underline = true, .emphasis = true, .tint = .selection } },
        .{ .facts = .{ .cursor = .enter, .active = true, .hovered = true }, .look = .{ .underline = true, .emphasis = true, .tint = .hover } },
        .{ .facts = .{ .cursor = .enter, .active = true, .hovered = true, .drop = .near }, .look = .{ .underline = true, .emphasis = true, .tint = .hover } },
        .{ .facts = .{ .cursor = .enter, .active = true, .hovered = true, .drop = .armed }, .look = .{ .underline = true, .emphasis = true, .tint = .selection } },
        .{ .facts = .{ .cursor = .kept }, .look = .{ .underline = false, .emphasis = false, .tint = .none } },
        .{ .facts = .{ .cursor = .kept, .drop = .near }, .look = .{ .underline = false, .emphasis = false, .tint = .hover } },
        .{ .facts = .{ .cursor = .kept, .drop = .armed }, .look = .{ .underline = false, .emphasis = true, .tint = .selection } },
        .{ .facts = .{ .cursor = .kept, .hovered = true }, .look = .{ .underline = false, .emphasis = false, .tint = .hover } },
        .{ .facts = .{ .cursor = .kept, .hovered = true, .drop = .near }, .look = .{ .underline = false, .emphasis = false, .tint = .hover } },
        .{ .facts = .{ .cursor = .kept, .hovered = true, .drop = .armed }, .look = .{ .underline = false, .emphasis = true, .tint = .selection } },
        .{ .facts = .{ .cursor = .kept, .active = true }, .look = .{ .underline = false, .emphasis = true, .tint = .none } },
        .{ .facts = .{ .cursor = .kept, .active = true, .drop = .near }, .look = .{ .underline = false, .emphasis = true, .tint = .hover } },
        .{ .facts = .{ .cursor = .kept, .active = true, .drop = .armed }, .look = .{ .underline = false, .emphasis = true, .tint = .selection } },
        .{ .facts = .{ .cursor = .kept, .active = true, .hovered = true }, .look = .{ .underline = false, .emphasis = true, .tint = .hover } },
        .{ .facts = .{ .cursor = .kept, .active = true, .hovered = true, .drop = .near }, .look = .{ .underline = false, .emphasis = true, .tint = .hover } },
        .{ .facts = .{ .cursor = .kept, .active = true, .hovered = true, .drop = .armed }, .look = .{ .underline = false, .emphasis = true, .tint = .selection } },
    };
    try std.testing.expectEqual(std.enums.values(Cursor).len * 2 * 2 * std.enums.values(@FieldType(Control, "drop")).len, cases.len);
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
    try std.testing.expectEqual(1 + std.enums.values(Cursor).len * 2, cases.len);
    for (cases) |case| {
        try std.testing.expectEqual(case.look, row(case.facts));
        try std.testing.expectEqualStrings(" ", mark(case.facts, true));
        if (case.facts == .live) {
            var current = case.facts;
            current.live.current = true;
            try std.testing.expectEqual(case.look, row(current));
            try std.testing.expectEqualStrings("✓", mark(current, true));
            try std.testing.expectEqualStrings("+", mark(current, false));
        }
    }
}
