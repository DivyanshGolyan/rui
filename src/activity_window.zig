const std = @import("std");
const activity_read = @import("activity_read.zig");
const activity_facts = @import("activity_facts.zig");

const Cursor = activity_facts.Search.Cursor;
const StepRange = activity_facts.StepRange;
const Page = activity_facts.Page;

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

pub const FeedRole = enum {
    hidden,
    watched,
    row,
    step,

    pub const setting: @import("session_settings.zig").SessionField = .provider;
    pub const published_tool: FeedRole = .step;

    pub fn visible(self: FeedRole) bool {
        return switch (self) {
            .hidden, .watched => false,
            .row, .step => true,
        };
    }

    pub fn joinsGroup(self: FeedRole) bool {
        return self == .step;
    }

    pub fn input(source: @import("source_kind.zig").SourceKind, delivered: bool) FeedRole {
        if (!source.personFacing()) return .hidden;
        if (delivered) return if (source == .person) .row else .hidden;
        return switch (source) {
            .person => .watched,
            .peer => .step,
            else => .row,
        };
    }

    pub fn ending(finished: bool) FeedRole {
        return if (finished) .hidden else .row;
    }

    fn tool(sign: @import("tool_presentation.zig").ToolPresentation.Sign) FeedRole {
        return switch (sign) {
            .finished, .sent, .failed, .stopped => published_tool,
            .needs_you, .active => .row,
        };
    }

    pub fn of(value: *const activity_facts.Item.Value) FeedRole {
        return switch (value.*) {
            .admission, .received, .user => |*message| input(message.origin.representative(), value.* == .user),
            .tool_result => |*result| tool(result.presentation.sign),
            .hosted_call => |*hosted| tool(hosted.presentation.sign),
            .turn_ended => |*ended| ending(ended.ending.sign() == .finished),
            .session_changed => |*change| if (change.field == setting) .row else .hidden,
            .assistant, .stop => .row,
            inline else => |_, kind| blk: {
                comptime std.debug.assert(activity_read.roleOf(kind) == .detail);
                break :blk .hidden;
            },
        };
    }
};

pub fn oneStep(key: Cursor, at: u64) StepRange {
    return .{ .first = key, .last = key, .first_at = at, .last_at = at, .count = 1 };
}

pub fn extendSteps(current: StepRange, incoming: StepRange, direction: Window.Direction) StepRange {
    const first, const last = if (direction == .forward) .{ current, incoming } else .{ incoming, current };
    return .{ .first = first.first, .last = last.last, .first_at = first.first_at, .last_at = last.last_at, .count = first.count + last.count };
}

pub const Row = union(enum) {
    item: *const activity_facts.Item,
    steps: StepRange,

    pub fn boundary(self: Row, direction: Window.Direction) Cursor {
        return switch (self) {
            .item => |item| .{ .position = item.position, .ordinal = item.ordinal },
            .steps => |range| if (direction == .forward) range.last else range.first,
        };
    }

    pub fn count(page: *const Page) usize {
        var n = page.count;
        for (page.groups) |range| n += @intFromBool(range != null);
        return n;
    }

    pub fn at(page: *const Page, index: usize) Row {
        if (page.groups[index]) |range| return .{ .steps = range };
        var slot = index;
        for (page.groups[0..index]) |range| slot -= @intFromBool(range != null);
        return .{ .item = &page.items[slot] };
    }
};

pub const Publication = struct {
    position: u64,
    ordinal: u64,
    steps: ?u64,
    at: ?u64,

    const Ordinals = struct { ordinal: u64, steps: u64 };

    fn clip(self: Publication, window: Window) error{CorruptStore}!?Ordinals {
        var result: Ordinals = .{ .ordinal = self.ordinal, .steps = self.steps orelse return error.CorruptStore };
        if (self.position != window.start.position) return result;
        const cursor = window.start.ordinal;
        const last = self.ordinal + (result.steps -| 1);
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
    const Request = activity_read.ActivityPage;
    const initial_width = 128;
    pub const max_width = 4096;

    page: *Page,
    window: Window,
    request: *const Request,
    band: Window.Range,
    width: u64 = initial_width,
    found: bool = false,
    pending: ?StepRange = null,
    ordinary: [Request.items]Address = undefined,
    last: ?Cursor = null,

    const Address = struct { key: Cursor, publication_at: ?u64 };
    const Selection = struct { items: []const Address, continuation: ?Cursor };

    pub fn selection(self: *const Projection) Selection {
        return .{ .items = self.ordinary[0..self.page.count], .continuation = if (self.page.more) self.last.? else null };
    }

    pub fn start(window: Window, request: *const Request, page: *Page) Projection {
        const skip = @intFromBool(window.request_position != 0 and window.request_ordinal == null);
        return .{ .window = window, .request = request, .page = page, .band = switch (window.direction) {
            .forward => .{ .lower = window.start.position + skip, .upper = @min(window.end, window.start.position + initial_width - 1) },
            .backward => .{ .lower = window.start.position -| (initial_width - 1), .upper = window.start.position - skip },
        } };
    }

    pub fn visit(self: *Projection, publication: Publication) error{CorruptStore}!bool {
        const page = self.page;
        if (self.pending == null and Row.count(page) == self.request.limit) return self.more();
        const fact = try publication.clip(self.window) orelse return true;
        self.found = true;
        if (fact.steps == 0 or self.request.view == .expanded) {
            self.flush();
            const count = @max(fact.steps, 1);
            for (0..count) |offset| {
                if (Row.count(page) == self.request.limit) return self.more();
                const ordinal = fact.ordinal + if (self.window.direction == .forward) offset else count - 1 - offset;
                self.item(.{ .position = publication.position, .ordinal = ordinal }, publication.at);
            }
            self.width = initial_width;
            return true;
        }
        const at = publication.at orelse return error.CorruptStore;
        const range: StepRange = .{
            .first = .{ .position = publication.position, .ordinal = fact.ordinal },
            .last = .{ .position = publication.position, .ordinal = fact.ordinal + fact.steps - 1 },
            .first_at = at,
            .last_at = at,
            .count = fact.steps,
        };
        if (self.pending) |*group| {
            group.* = extendSteps(group.*, range, self.window.direction);
        } else self.pending = range;
        return true;
    }

    pub const Next = enum { done, read, seek };

    pub fn advance(self: *Projection) Next {
        if (self.page.more) return .done;
        const empty = !self.found;
        self.found = false;
        self.width = @min(self.width * 4, max_width);
        switch (self.window.direction) {
            .forward => if (self.band.upper < self.window.end) {
                self.band.lower = self.band.upper + 1;
                self.band.upper = if (empty) self.window.end else @min(self.window.end, self.band.upper +| self.width);
                return if (empty) .seek else .read;
            },
            .backward => if (self.band.lower > 1) {
                self.band.upper = self.band.lower - 1;
                self.band.lower = if (empty) 0 else self.band.lower -| self.width;
                return if (empty) .seek else .read;
            },
        }
        self.flush();
        return .done;
    }

    pub fn seek(self: *Projection, occupied: ?u64) bool {
        const position = occupied orelse {
            self.flush();
            return false;
        };
        self.band = switch (self.window.direction) {
            .forward => .{ .lower = position, .upper = @min(self.window.end, position +| (self.width - 1)) },
            .backward => .{ .lower = position -| (self.width - 1), .upper = position },
        };
        return true;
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
        page.groups[Row.count(page)] = range;
        self.last = (Row{ .steps = range }).boundary(page.direction);
    }
};

test "grouped Activity keeps one range across read boundaries and excludes the cursor inside a batch" {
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
        try std.testing.expect(try view.visit(facts[index]));
        try std.testing.expectEqual(.read, view.advance());
        try std.testing.expectEqual(.seek, view.advance());
        try std.testing.expect(view.seek(facts[1 - index].position));
        try std.testing.expect(try view.visit(facts[1 - index]));
        try std.testing.expectEqual(.done, view.advance());
        try std.testing.expectEqual(1, Row.count(page));
        try std.testing.expectEqual(0, page.count);
        try std.testing.expectEqualDeep(StepRange{
            .first = .{ .position = 1, .ordinal = if (direction == .forward) 3 else 1 },
            .last = .{ .position = last, .ordinal = if (direction == .forward) 3 else 1 },
            .first_at = 300,
            .last_at = 200,
            .count = 4,
        }, Row.at(page, 0).steps);
        try std.testing.expect(!page.more);
    }
}

test "grouped Activity loads only singletons and continues beyond the whole final range" {
    const page = try std.testing.allocator.create(Page);
    defer std.testing.allocator.destroy(page);
    const request: activity_read.ActivityPage = .{ .view = .grouped, .limit = 3 };
    const window = try Window.of(&request, 7);
    page.* = .{ .end = window.end };
    var projection = Projection.start(window, &request, page);
    try std.testing.expect(try projection.visit(.{ .position = 1, .ordinal = 1, .steps = 1, .at = 10 }));
    try std.testing.expect(try projection.visit(.{ .position = 2, .ordinal = 0, .steps = 0, .at = null }));
    try std.testing.expect(try projection.visit(.{ .position = 3, .ordinal = 0, .steps = 1, .at = 20 }));
    try std.testing.expect(try projection.visit(.{ .position = 5, .ordinal = 1, .steps = 10000, .at = 30 }));
    try std.testing.expect(!try projection.visit(.{ .position = 6, .ordinal = 0, .steps = 0, .at = null }));
    try std.testing.expectEqual(.done, projection.advance());
    const selection = projection.selection();
    try std.testing.expectEqual(2, selection.items.len);
    try std.testing.expectEqual(Cursor{ .position = 1, .ordinal = 1 }, selection.items[0].key);
    try std.testing.expectEqual(10, selection.items[0].publication_at.?);
    try std.testing.expectEqual(Cursor{ .position = 2, .ordinal = 0 }, selection.items[1].key);
    try std.testing.expectEqual(null, selection.items[1].publication_at);
    try std.testing.expectEqual(Cursor{ .position = 5, .ordinal = 10000 }, selection.continuation.?);
    try std.testing.expectEqual(10001, Row.at(page, 2).steps.count);

    page.* = .{ .end = window.end };
    projection = Projection.start(window, &request, page);
    try std.testing.expectError(error.CorruptStore, projection.visit(.{ .position = 3, .ordinal = 1, .steps = 2, .at = null }));
}

test "Activity crosses a gap to a dense history without any band wider than the ceiling" {
    const page = try std.testing.allocator.create(Page);
    defer std.testing.allocator.destroy(page);
    const top = std.math.maxInt(i64) - 1;
    const dense = 3 * Projection.max_width;
    for ([_]Window.Direction{ .forward, .backward }) |direction| {
        const lowest: u64 = if (direction == .forward) top - dense + 1 else 1;
        const highest: u64 = lowest + dense - 1;
        const request: activity_read.ActivityPage = .{ .view = .grouped, .direction = direction, .limit = 1, .position = if (direction == .forward) 1 else top, .ordinal = 1 };
        const window = try Window.of(&request, top + 1);
        page.* = .{ .end = top, .direction = direction };
        var view = Projection.start(window, &request, page);
        var reads: usize = 0;
        var seen: u64 = 0;
        var next: Projection.Next = .read;
        while (next != .done) : (reads += 1) {
            try std.testing.expect(reads < 32);
            if (next == .seek) {
                const first = @max(view.band.lower, lowest);
                const last = @min(view.band.upper, highest);
                if (!view.seek(if (first > last) null else if (direction == .forward) first else last)) break;
            }
            const first = @max(view.band.lower, lowest);
            const last = @min(view.band.upper, highest);
            if (first <= last) {
                try std.testing.expect(view.band.upper - view.band.lower < Projection.max_width);
                for (0..last - first + 1) |offset| {
                    const position = if (direction == .forward) first + offset else last - offset;
                    try std.testing.expect(try view.visit(.{ .position = position, .ordinal = 1, .steps = 1, .at = 1 }));
                    seen += 1;
                }
            }
            next = view.advance();
        }
        try std.testing.expectEqual(dense, seen);
        try std.testing.expectEqual(dense, Row.at(page, 0).steps.count);
    }
}
