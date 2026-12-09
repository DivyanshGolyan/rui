const std = @import("std");
const activity_read = @import("activity_read.zig");
const feed_reads = @import("feed_reads.zig");

pub const Order = @FieldType(activity_read.ActivityPage, "direction");

pub fn readingIndex(order: Order, count: usize, index: usize) usize {
    return switch (order) {
        .forward => index,
        .backward => count - index - 1,
    };
}

pub fn keeps(length: u64, provisional: bool) bool {
    return length != 0 or provisional;
}

pub fn Scan(comptime Cursor: type) type {
    return struct {
        const Policy = feed_reads.Policy(Cursor);
        pub const Page = Policy.Page;

        pub fn considers(shown: bool, toggled: anytype, key: Cursor) bool {
            if (!shown) return false;
            const only = toggled orelse return true;
            return only.key.order(key) == .eq;
        }

        pub const Placement = struct { restarts: bool, stops: bool, ends_page: bool, new_row: bool };

        pub fn restarts(page: Page, pieces: u32) bool {
            return pieces > 1 and page.direction == .backward;
        }

        pub fn place(page: Page, key: Cursor, pieces: u32, length: u64) Placement {
            const pieced = pieces > 1;
            return .{
                .restarts = restarts(page, pieces),
                .stops = pieced,
                .ends_page = pieced and page.direction == .forward,
                .new_row = length != 0 and Policy.isNew(page, key),
            };
        }

        pub const Edges = struct { at_start: bool, at_end: bool };

        pub fn edges(page: Page, more: bool, stopped: bool) Edges {
            return .{
                .at_start = page.direction == .backward and !more and !stopped,
                .at_end = (page.direction == .backward or !more) and !(page.direction == .forward and stopped),
            };
        }
    };
}

const TestKey = struct {
    position: u64,

    pub fn order(a: TestKey, b: TestKey) std.math.Order {
        return std.math.order(a.position, b.position);
    }
};
const TestScan = Scan(TestKey);

test "a backward page's items are read last to first, a forward page's first to last" {
    const Case = struct { order: Order, count: usize, index: usize, want: usize };
    const cases = [_]Case{
        .{ .order = .forward, .count = 1, .index = 0, .want = 0 },
        .{ .order = .forward, .count = 3, .index = 0, .want = 0 },
        .{ .order = .forward, .count = 3, .index = 2, .want = 2 },
        .{ .order = .backward, .count = 1, .index = 0, .want = 0 },
        .{ .order = .backward, .count = 3, .index = 0, .want = 2 },
        .{ .order = .backward, .count = 3, .index = 1, .want = 1 },
        .{ .order = .backward, .count = 3, .index = 2, .want = 0 },
    };
    for (cases) |case| try std.testing.expectEqual(case.want, readingIndex(case.order, case.count, case.index));
}

test "a scan considers a shown item, and only the toggled tool's row when one is toggled" {
    const Toggled = struct { key: TestKey, open: bool };
    const Case = struct { shown: bool, toggled: ?Toggled, key: u64, want: bool };
    const cases = [_]Case{
        .{ .shown = true, .toggled = null, .key = 5, .want = true },
        .{ .shown = false, .toggled = null, .key = 5, .want = false },
        .{ .shown = true, .toggled = .{ .key = .{ .position = 5 }, .open = true }, .key = 5, .want = true },
        .{ .shown = true, .toggled = .{ .key = .{ .position = 5 }, .open = false }, .key = 5, .want = true },
        .{ .shown = true, .toggled = .{ .key = .{ .position = 4 }, .open = true }, .key = 5, .want = false },
        .{ .shown = true, .toggled = .{ .key = .{ .position = 6 }, .open = false }, .key = 5, .want = false },
        .{ .shown = false, .toggled = .{ .key = .{ .position = 5 }, .open = true }, .key = 5, .want = false },
    };
    for (cases) |case| try std.testing.expectEqual(case.want, TestScan.considers(case.shown, case.toggled, .{ .position = case.key }));
}

test "a rendered row is kept when it drew something or is a provisional admission" {
    const Case = struct { length: u64, provisional: bool, want: bool };
    const cases = [_]Case{
        .{ .length = 0, .provisional = false, .want = false },
        .{ .length = 0, .provisional = true, .want = true },
        .{ .length = 1, .provisional = false, .want = true },
        .{ .length = 1, .provisional = true, .want = true },
    };
    for (cases) |case| try std.testing.expectEqual(case.want, keeps(case.length, case.provisional));
}

test "a row in pieces stops the scan: forward it ends the page, backward it restarts the window at its last piece" {
    const Want = TestScan.Placement;
    const Case = struct { direction: @FieldType(TestScan.Page, "direction"), novelty_after: ?u64, key: u64, pieces: u32, length: u64, want: Want };
    const cases = [_]Case{
        .{ .direction = .forward, .novelty_after = null, .key = 5, .pieces = 1, .length = 3, .want = .{ .restarts = false, .stops = false, .ends_page = false, .new_row = true } },
        .{ .direction = .forward, .novelty_after = null, .key = 5, .pieces = 0, .length = 0, .want = .{ .restarts = false, .stops = false, .ends_page = false, .new_row = false } },
        .{ .direction = .forward, .novelty_after = null, .key = 5, .pieces = 2, .length = 3, .want = .{ .restarts = false, .stops = true, .ends_page = true, .new_row = true } },
        .{ .direction = .backward, .novelty_after = null, .key = 5, .pieces = 1, .length = 3, .want = .{ .restarts = false, .stops = false, .ends_page = false, .new_row = true } },
        .{ .direction = .backward, .novelty_after = null, .key = 5, .pieces = 2, .length = 3, .want = .{ .restarts = true, .stops = true, .ends_page = false, .new_row = true } },
        .{ .direction = .backward, .novelty_after = null, .key = 5, .pieces = 9, .length = 0, .want = .{ .restarts = true, .stops = true, .ends_page = false, .new_row = false } },
        .{ .direction = .forward, .novelty_after = 5, .key = 5, .pieces = 1, .length = 3, .want = .{ .restarts = false, .stops = false, .ends_page = false, .new_row = false } },
        .{ .direction = .forward, .novelty_after = 4, .key = 5, .pieces = 1, .length = 3, .want = .{ .restarts = false, .stops = false, .ends_page = false, .new_row = true } },
        .{ .direction = .forward, .novelty_after = 6, .key = 5, .pieces = 2, .length = 3, .want = .{ .restarts = false, .stops = true, .ends_page = true, .new_row = false } },
    };
    for (cases) |case| {
        const page: TestScan.Page = .{
            .direction = case.direction,
            .kinds = .all,
            .started_from = null,
            .from = null,
            .novelty_after = if (case.novelty_after) |position| .{ .position = position } else null,
        };
        try std.testing.expectEqual(case.want, TestScan.place(page, .{ .position = case.key }, case.pieces, case.length));
        try std.testing.expectEqual(case.want.restarts, TestScan.restarts(page, case.pieces));
    }
}

test "a page is at the start only going backward with no more and no stop, and at the end unless a forward scan stopped or more follows" {
    const Want = TestScan.Edges;
    const Case = struct { direction: @FieldType(TestScan.Page, "direction"), more: bool, stopped: bool, want: Want };
    const cases = [_]Case{
        .{ .direction = .backward, .more = false, .stopped = false, .want = .{ .at_start = true, .at_end = true } },
        .{ .direction = .backward, .more = true, .stopped = false, .want = .{ .at_start = false, .at_end = true } },
        .{ .direction = .backward, .more = false, .stopped = true, .want = .{ .at_start = false, .at_end = true } },
        .{ .direction = .backward, .more = true, .stopped = true, .want = .{ .at_start = false, .at_end = true } },
        .{ .direction = .forward, .more = false, .stopped = false, .want = .{ .at_start = false, .at_end = true } },
        .{ .direction = .forward, .more = true, .stopped = false, .want = .{ .at_start = false, .at_end = false } },
        .{ .direction = .forward, .more = false, .stopped = true, .want = .{ .at_start = false, .at_end = false } },
        .{ .direction = .forward, .more = true, .stopped = true, .want = .{ .at_start = false, .at_end = false } },
    };
    for (cases) |case| {
        const page: TestScan.Page = .{ .direction = case.direction, .kinds = .all, .started_from = null, .from = null };
        try std.testing.expectEqual(case.want, TestScan.edges(page, case.more, case.stopped));
    }
}
