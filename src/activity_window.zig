//! Where one activity page reads and what it checks once its rows are read, from the request's cursor and the
//! Session's next position. store/domain/reads.zig runs the reads.
const std = @import("std");
const activity_read = @import("activity_read.zig");
const activity_facts = @import("activity_facts.zig");

const Cursor = activity_facts.Search.Cursor;

/// Where one activity page reads, from the request's cursor and the Session's next position.
pub const Window = struct {
    end: u64,
    direction: Direction,
    /// The row the page's read starts from: after it going forward, at it going backward.
    start: Cursor,
    request_position: u64,
    request_ordinal: ?u64,
    assistants: bool,

    pub const Direction = @FieldType(activity_read.ActivityPage, "direction");
    /// An ordinal past every row at its position.
    const whole: u64 = std.math.maxInt(i64);

    /// A page ends at the request's end, or else at the Session's last position (`next` is at least 1); an end past
    /// the Session or a position past the end names no row. A backward page from position 0 starts at the end.
    pub fn of(request: *const activity_read.ActivityPage, next: u64) error{InvalidCursor}!Window {
        const end = request.end orelse next - 1;
        if (end >= next or request.position > end) return error.InvalidCursor;
        return .{
            .end = end,
            .direction = request.direction,
            .start = switch (request.direction) {
                .forward => .{ .position = request.position, .ordinal = request.ordinal orelse whole },
                .backward => if (request.position == 0)
                    .{ .position = end, .ordinal = whole }
                else
                    .{ .position = request.position, .ordinal = request.ordinal orelse 0 },
            },
            .request_position = request.position,
            .request_ordinal = request.ordinal,
            .assistants = request.kinds.contains(.assistant),
        };
    }

    /// What a page checks and aggregates once its rows are read.
    pub const Tail = struct {
        /// The positions whose assistant entries must all be shown, when the page asks for them and any lie between.
        assistants: ?Range,
        /// The position the page's aggregates are taken at.
        aggregates_at: u64,
        /// The last row's ordinal there, when a forward page stops before its end.
        aggregates_ordinal: ?u64,
    };

    pub const Range = struct { lower: u64, upper: u64 };

    /// `boundary` is the page's last row when more rows follow it.
    pub fn tail(window: Window, boundary: ?Cursor) Tail {
        const lower, const upper, const last: ?Cursor = switch (window.direction) {
            .forward => .{ window.request_position + 1, if (boundary) |row| row.position else window.end, boundary },
            .backward => .{
                if (boundary) |row| row.position else 0,
                if (window.request_position == 0)
                    window.end
                else
                    @min(window.end, window.request_position - @intFromBool((window.request_ordinal orelse 0) == 0)),
                null,
            },
        };
        return .{
            .assistants = if (window.assistants and lower <= upper) .{ .lower = lower, .upper = upper } else null,
            .aggregates_at = activity_facts.Aggregates.position(window.end, window.direction == .forward, boundary != null, if (last) |row| row.position else null),
            .aggregates_ordinal = if (last) |row| row.ordinal else null,
        };
    }
};

test "an activity page's window checks its cursor and starts its read where the cursor points" {
    const whole: u64 = std.math.maxInt(i64);
    const Case = struct { end: ?u64 = null, position: u64 = 0, ordinal: ?u64 = null, direction: Window.Direction, window: error{InvalidCursor}!struct { end: u64, start: Cursor } };
    const cases = [_]Case{
        .{ .direction = .forward, .window = .{ .end = 9, .start = .{ .position = 0, .ordinal = whole } } },
        .{ .direction = .backward, .window = .{ .end = 9, .start = .{ .position = 9, .ordinal = whole } } },
        .{ .direction = .backward, .ordinal = 3, .window = .{ .end = 9, .start = .{ .position = 9, .ordinal = whole } } },
        .{ .direction = .forward, .position = 4, .window = .{ .end = 9, .start = .{ .position = 4, .ordinal = whole } } },
        .{ .direction = .forward, .position = 4, .ordinal = 2, .window = .{ .end = 9, .start = .{ .position = 4, .ordinal = 2 } } },
        .{ .direction = .backward, .position = 4, .window = .{ .end = 9, .start = .{ .position = 4, .ordinal = 0 } } },
        .{ .direction = .backward, .position = 4, .ordinal = 2, .window = .{ .end = 9, .start = .{ .position = 4, .ordinal = 2 } } },
        .{ .end = 6, .direction = .forward, .position = 6, .window = .{ .end = 6, .start = .{ .position = 6, .ordinal = whole } } },
        .{ .end = 6, .direction = .backward, .window = .{ .end = 6, .start = .{ .position = 6, .ordinal = whole } } },
        .{ .end = 9, .direction = .forward, .window = .{ .end = 9, .start = .{ .position = 0, .ordinal = whole } } },
        .{ .end = 10, .direction = .forward, .window = error.InvalidCursor },
        .{ .end = 6, .direction = .backward, .position = 7, .window = error.InvalidCursor },
        .{ .direction = .forward, .position = 10, .window = error.InvalidCursor },
        .{ .direction = .forward, .position = 9, .window = .{ .end = 9, .start = .{ .position = 9, .ordinal = whole } } },
    };
    for (cases) |case| {
        const request: activity_read.ActivityPage = .{ .end = case.end, .position = case.position, .ordinal = case.ordinal, .direction = case.direction };
        const window = Window.of(&request, 10);
        const expected = case.window catch |err| {
            try std.testing.expectError(err, window);
            continue;
        };
        const got = try window;
        try std.testing.expectEqual(expected.end, got.end);
        try std.testing.expectEqual(expected.start, got.start);
    }
    // The first position of a fresh Session is its only row.
    const fresh = try Window.of(&.{}, 1);
    try std.testing.expectEqual(@as(u64, 0), fresh.end);
}

test "an activity page checks assistant entries between its cursor and its last row, and aggregates where it stops" {
    const Kinds = activity_read.ActivityPage.Kinds;
    const Case = struct {
        direction: Window.Direction,
        position: u64 = 0,
        ordinal: ?u64 = null,
        kinds: Kinds = .full,
        boundary: ?Cursor = null,
        assistants: ?Window.Range,
        at: u64 = 20,
        at_ordinal: ?u64 = null,
    };
    const cases = [_]Case{
        // Forward: from after the cursor to the boundary, or to the end when nothing follows.
        .{ .direction = .forward, .assistants = .{ .lower = 1, .upper = 20 } },
        .{ .direction = .forward, .position = 5, .assistants = .{ .lower = 6, .upper = 20 } },
        .{ .direction = .forward, .position = 5, .boundary = .{ .position = 12, .ordinal = 3 }, .assistants = .{ .lower = 6, .upper = 12 }, .at = 12, .at_ordinal = 3 },
        .{ .direction = .forward, .position = 12, .boundary = .{ .position = 12, .ordinal = 3 }, .assistants = null, .at = 12, .at_ordinal = 3 },
        .{ .direction = .forward, .position = 20, .assistants = null },
        .{ .direction = .forward, .kinds = .initOne(.user), .assistants = null },
        .{ .direction = .forward, .kinds = .initOne(.user), .boundary = .{ .position = 7, .ordinal = 0 }, .assistants = null, .at = 7, .at_ordinal = 0 },
        // Backward: from the boundary (or the first position) up to the cursor, short of it when the cursor names a whole position.
        .{ .direction = .backward, .assistants = .{ .lower = 0, .upper = 20 } },
        .{ .direction = .backward, .ordinal = 4, .assistants = .{ .lower = 0, .upper = 20 } },
        .{ .direction = .backward, .boundary = .{ .position = 15, .ordinal = 1 }, .assistants = .{ .lower = 15, .upper = 20 } },
        .{ .direction = .backward, .position = 9, .assistants = .{ .lower = 0, .upper = 8 } },
        .{ .direction = .backward, .position = 9, .ordinal = 0, .assistants = .{ .lower = 0, .upper = 8 } },
        .{ .direction = .backward, .position = 9, .ordinal = 2, .assistants = .{ .lower = 0, .upper = 9 } },
        .{ .direction = .backward, .position = 9, .boundary = .{ .position = 9, .ordinal = 1 }, .assistants = null },
        .{ .direction = .backward, .position = 9, .ordinal = 2, .boundary = .{ .position = 9, .ordinal = 1 }, .assistants = .{ .lower = 9, .upper = 9 } },
        .{ .direction = .backward, .position = 1, .boundary = .{ .position = 1, .ordinal = 0 }, .assistants = null },
        .{ .direction = .backward, .position = 9, .kinds = .initOne(.call), .assistants = null },
    };
    for (cases) |case| {
        const request: activity_read.ActivityPage = .{ .position = case.position, .ordinal = case.ordinal, .direction = case.direction, .kinds = case.kinds };
        const got = (try Window.of(&request, 21)).tail(case.boundary);
        try std.testing.expectEqual(case.assistants, got.assistants);
        try std.testing.expectEqual(case.at, got.aggregates_at);
        try std.testing.expectEqual(case.at_ordinal, got.aggregates_ordinal);
    }
}
