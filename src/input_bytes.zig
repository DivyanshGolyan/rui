const std = @import("std");

pub fn admit(decoded: u64, count: u64, limit: u64) error{ContentTooLarge}!u64 {
    const next = std.math.add(u64, decoded, count) catch return error.ContentTooLarge;
    if (next > limit) return error.ContentTooLarge;
    return next;
}

pub const Ending = struct {
    utf8_complete: bool,
    schema_done: ?bool,
    require_text: bool,
    decoded: u64,
};

pub const EndingError = error{ InvalidUtf8, InvalidOutputSchema, EmptyMessageInput };

pub fn finish(ending: Ending) EndingError!void {
    if (!ending.utf8_complete) return error.InvalidUtf8;
    if (!(ending.schema_done orelse true)) return error.InvalidOutputSchema;
    if (ending.require_text and ending.decoded == 0) return error.EmptyMessageInput;
}

test "input bytes fit their limit, and a sum past u64 is too large" {
    const max = std.math.maxInt(u64);
    const Case = struct { decoded: u64, count: u64, limit: u64, want: error{ContentTooLarge}!u64 };
    const cases = [_]Case{
        .{ .decoded = 0, .count = 0, .limit = 0, .want = 0 },
        .{ .decoded = 0, .count = 1, .limit = 0, .want = error.ContentTooLarge },
        .{ .decoded = 2, .count = 3, .limit = 5, .want = 5 },
        .{ .decoded = 2, .count = 3, .limit = 4, .want = error.ContentTooLarge },
        .{ .decoded = 0, .count = 4, .limit = 5, .want = 4 },
        .{ .decoded = max, .count = 0, .limit = max, .want = max },
        .{ .decoded = max, .count = 1, .limit = max, .want = error.ContentTooLarge },
        .{ .decoded = max - 1, .count = 1, .limit = max, .want = max },
    };
    for (cases) |case| {
        if (case.want) |want| {
            try std.testing.expectEqual(want, try admit(case.decoded, case.count, case.limit));
        } else |err| try std.testing.expectError(err, admit(case.decoded, case.count, case.limit));
    }
}

test "ended input is refused for broken UTF-8 first, then an unfinished schema, then missing required text" {
    const Case = struct { ending: Ending, want: EndingError!void };
    const cases = [_]Case{
        .{ .ending = .{ .utf8_complete = true, .schema_done = null, .require_text = false, .decoded = 0 }, .want = {} },
        .{ .ending = .{ .utf8_complete = true, .schema_done = null, .require_text = true, .decoded = 1 }, .want = {} },
        .{ .ending = .{ .utf8_complete = true, .schema_done = null, .require_text = true, .decoded = 0 }, .want = error.EmptyMessageInput },
        .{ .ending = .{ .utf8_complete = true, .schema_done = true, .require_text = false, .decoded = 2 }, .want = {} },
        .{ .ending = .{ .utf8_complete = true, .schema_done = false, .require_text = false, .decoded = 0 }, .want = error.InvalidOutputSchema },
        .{ .ending = .{ .utf8_complete = true, .schema_done = false, .require_text = true, .decoded = 0 }, .want = error.InvalidOutputSchema },
        .{ .ending = .{ .utf8_complete = false, .schema_done = null, .require_text = false, .decoded = 3 }, .want = error.InvalidUtf8 },
        .{ .ending = .{ .utf8_complete = false, .schema_done = false, .require_text = true, .decoded = 0 }, .want = error.InvalidUtf8 },
        .{ .ending = .{ .utf8_complete = false, .schema_done = true, .require_text = false, .decoded = 1 }, .want = error.InvalidUtf8 },
    };
    for (cases) |case| {
        if (case.want) |_| {
            try finish(case.ending);
        } else |err| try std.testing.expectError(err, finish(case.ending));
    }
}
