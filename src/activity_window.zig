const std = @import("std");
const activity_read = @import("activity_read.zig");
const activity_facts = @import("activity_facts.zig");

const Cursor = activity_facts.Search.Cursor;

pub const Window = struct {
    end: u64,
    direction: Direction,
    start: Cursor,
    request_position: u64,
    request_ordinal: ?u64,
    assistants: bool,

    pub const Direction = @FieldType(activity_read.ActivityPage, "direction");
    const whole: u64 = std.math.maxInt(i64);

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

    pub const Tail = struct {
        assistants: ?Range,
        aggregates_at: u64,
        aggregates_ordinal: ?u64,
    };

    pub const Range = struct { lower: u64, upper: u64 };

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
        .{ .direction = .forward, .assistants = .{ .lower = 1, .upper = 20 } },
        .{ .direction = .forward, .position = 5, .assistants = .{ .lower = 6, .upper = 20 } },
        .{ .direction = .forward, .position = 5, .boundary = .{ .position = 12, .ordinal = 3 }, .assistants = .{ .lower = 6, .upper = 12 }, .at = 12, .at_ordinal = 3 },
        .{ .direction = .forward, .position = 12, .boundary = .{ .position = 12, .ordinal = 3 }, .assistants = null, .at = 12, .at_ordinal = 3 },
        .{ .direction = .forward, .position = 20, .assistants = null },
        .{ .direction = .forward, .kinds = .initOne(.user), .assistants = null },
        .{ .direction = .forward, .kinds = .initOne(.user), .boundary = .{ .position = 7, .ordinal = 0 }, .assistants = null, .at = 7, .at_ordinal = 0 },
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

pub const Publication = struct {
    position: u64,
    ordinal: u64,
    steps: u64,
    at: ?u64,

    fn clip(self: Publication, window: Window) ?Publication {
        if (self.position != window.start.position) return self;
        const cursor = window.start.ordinal;
        const last = self.ordinal + (self.steps -| 1);
        var result = self;
        switch (window.direction) {
            .forward => {
                if (cursor >= last) return null;
                if (cursor >= self.ordinal) {
                    result.ordinal = cursor + 1;
                    result.steps = last - cursor;
                }
            },
            .backward => {
                if (cursor <= self.ordinal) return null;
                if (cursor <= last) result.steps = cursor - self.ordinal;
            },
        }
        return result;
    }
};

pub const Projection = struct {
    const StepRange = activity_facts.StepRange;
    const Page = activity_facts.Page;
    const Request = activity_read.ActivityPage;
    const initial_width = 128;
    pub const max_width = 4096;

    page: *Page,
    window: Window,
    request: *const Request,
    band: Window.Range,
    width: u64 = initial_width,
    pending: ?StepRange = null,
    ordinary: [Request.items]struct { key: Cursor, publication_at: ?u64 } = undefined,
    last: ?Cursor = null,
    corrupt: bool = false,

    pub fn start(window: Window, request: *const Request, page: *Page) Projection {
        return .{ .window = window, .request = request, .page = page, .band = switch (window.direction) {
            .forward => .{ .lower = window.start.position, .upper = @min(window.end, window.start.position + initial_width - 1) },
            .backward => .{ .lower = window.start.position -| (initial_width - 1), .upper = window.start.position },
        } };
    }

    pub fn visit(self: *Projection, publication: *const Publication) bool {
        const fact = publication.clip(self.window) orelse return true;
        const page = self.page;
        if (fact.steps == 0 or self.request.view == .expanded) {
            self.flush();
            const count = @max(fact.steps, 1);
            for (0..count) |offset| {
                if (page.rowCount() == self.request.limit) return self.more();
                const ordinal = fact.ordinal + if (self.window.direction == .forward) offset else count - 1 - offset;
                self.item(.{ .position = fact.position, .ordinal = ordinal }, fact.at);
            }
            self.width = initial_width;
            return true;
        }
        if (self.pending == null and page.rowCount() == self.request.limit) return self.more();
        const at = fact.at orelse {
            self.corrupt = true;
            return false;
        };
        const range: StepRange = .{
            .first = .{ .position = fact.position, .ordinal = fact.ordinal },
            .last = .{ .position = fact.position, .ordinal = fact.ordinal + fact.steps - 1 },
            .first_at = at,
            .last_at = at,
            .count = fact.steps,
        };
        if (self.pending) |*group| {
            const first, const last = if (self.window.direction == .forward) .{ group.*, range } else .{ range, group.* };
            group.* = .{ .first = first.first, .first_at = first.first_at, .last = last.last, .last_at = last.last_at, .count = first.count + last.count };
        } else self.pending = range;
        return true;
    }

    pub fn advance(self: *Projection) error{CorruptStore}!bool {
        if (self.corrupt) return error.CorruptStore;
        if (self.page.more) return false;
        self.width = @min(self.width * 4, max_width);
        switch (self.window.direction) {
            .forward => if (self.band.upper < self.window.end) {
                self.band.lower = self.band.upper + 1;
                self.band.upper = @min(self.window.end, self.band.upper + self.width);
                return true;
            },
            .backward => if (self.band.lower > 1) {
                self.band.upper = self.band.lower - 1;
                self.band.lower -|= self.width;
                return true;
            },
        }
        self.flush();
        return false;
    }

    fn more(self: *Projection) bool {
        self.page.more = true;
        return false;
    }

    fn item(self: *Projection, address: Cursor, at: ?u64) void {
        const page = self.page;
        self.ordinary[page.count] = .{ .key = address, .publication_at = if (address.ordinal == 0) null else at };
        page.count += 1;
        self.last = address;
    }

    fn flush(self: *Projection) void {
        const page = self.page;
        const range = self.pending orelse return;
        self.pending = null;
        if (range.count == 1) return self.item(range.first, range.first_at);
        page.groups[page.rowCount()] = range;
        self.last = range.boundary(page.direction);
    }
};

test "grouped Activity keeps one range across read boundaries and excludes the cursor inside a batch" {
    const Page = activity_facts.Page;
    const Request = activity_read.ActivityPage;
    const page = try std.testing.allocator.create(Page);
    defer std.testing.allocator.destroy(page);
    const last = 5 * Projection.initial_width + 1;
    for ([_]Window.Direction{ .forward, .backward }) |direction| {
        const request: Request = .{ .direction = direction, .limit = 1, .view = .grouped, .position = if (direction == .forward) 1 else last, .ordinal = 2 };
        const window = try Window.of(&request, last + 1);
        var view = Projection.start(window, &request, page);
        page.* = .{ .end = last, .direction = direction };
        const facts = [_]Publication{
            .{ .position = 1, .ordinal = 1, .steps = 3, .at = 300 },
            .{ .position = last, .ordinal = 1, .steps = 3, .at = 200 },
        };
        const index: usize = @intFromBool(direction == .backward);
        try std.testing.expect(view.visit(&facts[index]));
        try std.testing.expect(try view.advance());
        try std.testing.expect(try view.advance());
        try std.testing.expect(view.visit(&facts[1 - index]));
        try std.testing.expect(!try view.advance());
        try std.testing.expectEqual(1, page.rowCount());
        try std.testing.expectEqual(0, page.count);
        try std.testing.expectEqualDeep(activity_facts.StepRange{
            .first = .{ .position = 1, .ordinal = if (direction == .forward) 3 else 1 },
            .last = .{ .position = last, .ordinal = if (direction == .forward) 3 else 1 },
            .first_at = 300,
            .last_at = 200,
            .count = 4,
        }, page.row(0).steps);
        try std.testing.expect(!page.more);
    }
}
