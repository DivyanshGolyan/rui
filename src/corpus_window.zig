const std = @import("std");
const wordByte = @import("session_search_cursor.zig").wordByte;

pub const Span = union(enum) {
    skip,
    index: struct { start: usize, end: usize },
};

pub fn of(window: []const u8, continues_word: bool, more_follows: bool) Span {
    var start: usize = 0;
    if (continues_word) while (start < window.len and wordByte(window[start])) {
        start += 1;
    };
    var end = window.len;
    if (more_follows) while (end > start and wordByte(window[end - 1])) {
        end -= 1;
    };
    if (end == start) return .skip;
    return .{ .index = .{ .start = start, .end = end } };
}

test "a window indexes its whole words only: a word carried in from the last window or cut by the next is left out, and a window of one word is skipped" {
    const Row = struct { window: []const u8, continues_word: bool, more_follows: bool, want: Span };
    for ([_]Row{
        .{ .window = "alpha beta", .continues_word = false, .more_follows = false, .want = .{ .index = .{ .start = 0, .end = 10 } } },
        .{ .window = "alpha beta", .continues_word = true, .more_follows = false, .want = .{ .index = .{ .start = 5, .end = 10 } } },
        .{ .window = "alpha beta", .continues_word = false, .more_follows = true, .want = .{ .index = .{ .start = 0, .end = 6 } } },
        .{ .window = "alpha beta", .continues_word = true, .more_follows = true, .want = .{ .index = .{ .start = 5, .end = 6 } } },
        .{ .window = " beta ", .continues_word = true, .more_follows = true, .want = .{ .index = .{ .start = 0, .end = 6 } } },
        .{ .window = "alpha", .continues_word = true, .more_follows = false, .want = .skip },
        .{ .window = "alpha", .continues_word = false, .more_follows = true, .want = .skip },
        .{ .window = "alpha", .continues_word = true, .more_follows = true, .want = .skip },
        .{ .window = "alpha", .continues_word = false, .more_follows = false, .want = .{ .index = .{ .start = 0, .end = 5 } } },
        .{ .window = "a1\xc3\xa9", .continues_word = false, .more_follows = true, .want = .skip },
        .{ .window = "a_1\xc3\xa9", .continues_word = true, .more_follows = true, .want = .{ .index = .{ .start = 1, .end = 2 } } },
        .{ .window = "ab cd", .continues_word = true, .more_follows = true, .want = .{ .index = .{ .start = 2, .end = 3 } } },
        .{ .window = "   ", .continues_word = true, .more_follows = true, .want = .{ .index = .{ .start = 0, .end = 3 } } },
    }) |row| try std.testing.expectEqual(row.want, of(row.window, row.continues_word, row.more_follows));
}
