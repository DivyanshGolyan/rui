const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;
const Reference = @import("change_ring.zig").Id;

pub const Query = Bounded(256);
pub const Cursor = Bounded(512);
pub const Label = Bounded(@import("tool_presentation.zig").max_label_bytes);
pub const Snippet = Bounded(160);
pub const capacity = 64;
pub const session_limit = 1024;

pub const Target = struct {
    session: Reference,
    position: u64,
    ordinal: u64,
};

pub const Row = struct {
    target: Target,
    label: ?Label,
    snippet: Snippet,
    highlight: struct { offset: u16, length: u16 } = .{ .offset = 0, .length = 0 },
    kind: enum { user, assistant, call } = .user,
    archived: bool,
};

pub const Choice = struct { generation: u64, target: Target };

pub const Page = struct {
    rows: []const Row,
    next: ?Cursor,
    catching_up: bool,
};

pub const Status = enum { idle, loading, ready, building, failed, unsupported };
pub const Request = union(enum) { start: Query, next: Cursor };
pub const Work = struct { generation: u64, request: Request };

pub const Presentation = struct {
    generation: u64,
    query: []const u8,
    cursor: usize,
    rows: []const Row,
    selected: ?usize,
    status: Status,
    catching_up: bool,
    limited: bool,
};

pub const Event = union(enum) {
    open: bool,
    close,
    text: []const u8,
    key: enum { left, right, home, end, backspace, delete, previous, next, enter, refresh },
    choose: Choice,
    viewport: struct { top: usize, height: usize },
    page: struct { generation: u64, page: Page },
    failure: struct { generation: u64, status: Status, at_ms: u64 = 0 },
    restart: u64,
    retry,
    take_work,
    take_target,
    poll: struct { busy: bool, upgrading: bool, at_ms: u64 },
    interrupted,
    landing: Target,
    arrived: Reference,
    abandon_landing,
};

pub const Effect = struct {
    accepted: bool = false,
    focus_chat: bool = false,
    follow: bool = false,
    work: ?Work = null,
    target: ?Target = null,
    cancel: bool = false,
};

/// Owns the search interaction, including requests and their selected targets.
pub const Search = struct {
    const Phase = enum { idle, loading, ready, paging, building, failed, unsupported };
    opened: bool = false,
    return_chat: bool = false,
    query: Query = .{},
    cursor: usize = 0,
    generation: u64 = 0,
    rows: [capacity]Row = undefined,
    count: usize = 0,
    seen: [session_limit]Reference = undefined,
    seen_count: usize = 0,
    limited: bool = false,
    selected: ?usize = null,
    next: ?Cursor = null,
    phase: Phase = .idle,
    catching_up: bool = false,
    work: ?Work = null,
    pending: ?Work = null,
    target: ?Target = null,
    landing_target: ?Target = null,
    retry_at: u64 = 0,

    pub fn presentation(self: *const Search) ?Presentation {
        if (!self.opened) return null;
        return .{
            .generation = self.generation,
            .query = self.query.slice(),
            .cursor = self.cursor,
            .rows = self.rows[0..self.count],
            .selected = self.selected,
            .status = switch (self.phase) {
                .idle => .idle,
                .loading => .loading,
                // A page can come back empty with more to read: the Host scans a slice of candidates per page.
                // Until a row arrives or the Host says it has no more, the search is still searching.
                .paging => if (self.count == 0) .loading else .ready,
                .ready => .ready,
                .building => .building,
                .failed => .failed,
                .unsupported => .unsupported,
            },
            .catching_up = self.catching_up,
            .limited = self.limited,
        };
    }

    pub fn step(self: *Search, event: Event) Effect {
        var effect: Effect = .{};
        switch (event) {
            .open => |return_chat| if (!self.opened) {
                self.opened = true;
                self.return_chat = return_chat;
            },
            .close => {
                effect.focus_chat = self.opened and self.return_chat;
                self.opened = false;
                self.query = .{};
                self.cursor = 0;
                self.reset();
                self.phase = .idle;
                self.work = null;
                self.pending = null;
                self.target = null;
            },
            .text => |text| {
                if (!self.opened or self.query.len + text.len > self.query.bytes.len or !std.unicode.utf8ValidateSlice(text)) return effect;
                std.mem.copyBackwards(u8, self.query.bytes[self.cursor + text.len .. self.query.len + text.len], self.query.bytes[self.cursor..self.query.len]);
                @memcpy(self.query.bytes[self.cursor..][0..text.len], text);
                self.cursor += text.len;
                self.query.len += text.len;
                self.phase = self.begin();
                effect.follow = true;
            },
            .key => |key| {
                if (!self.opened) return effect;
                switch (key) {
                    .left => self.cursor = previous(self.query.slice(), self.cursor),
                    .right => self.cursor = following(self.query.slice(), self.cursor),
                    .home => self.cursor = 0,
                    .end => self.cursor = self.query.len,
                    .backspace => {
                        if (self.cursor == 0) return effect;
                        const start = previous(self.query.slice(), self.cursor);
                        std.mem.copyForwards(u8, self.query.bytes[start..], self.query.bytes[self.cursor..self.query.len]);
                        self.query.len -= self.cursor - start;
                        self.cursor = start;
                        self.phase = self.begin();
                        effect.follow = true;
                    },
                    .delete => {
                        if (self.cursor == self.query.len) return effect;
                        const end = following(self.query.slice(), self.cursor);
                        std.mem.copyForwards(u8, self.query.bytes[self.cursor..], self.query.bytes[end..self.query.len]);
                        self.query.len -= end - self.cursor;
                        self.phase = self.begin();
                        effect.follow = true;
                    },
                    .previous, .next => {
                        if (self.count != 0) {
                            const index = self.selected orelse 0;
                            self.selected = if (key == .previous) (if (index == 0) self.count - 1 else index - 1) else (index + 1) % self.count;
                            self.target = self.rows[self.selected.?].target;
                            if (self.selected.? + 4 >= self.count) self.phase = self.more();
                        } else self.target = null;
                        effect.follow = true;
                    },
                    .enter => {
                        self.target = if (self.selected) |index| self.rows[index].target else null;
                        if (self.target == null) self.phase = self.retry();
                    },
                    .refresh => {
                        self.phase = self.begin();
                        effect.follow = true;
                    },
                }
            },
            .choose => |choice| if (self.opened and choice.generation == self.generation) {
                for (self.rows[0..self.count], 0..) |row, index| {
                    if (std.meta.eql(row.target, choice.target)) {
                        self.selected = index;
                        self.target = choice.target;
                        effect.follow = true;
                        break;
                    }
                }
            },
            .viewport => |viewport| if (self.opened and viewport.top + viewport.height + 4 >= self.count * 2) {
                self.phase = self.more();
            },
            .page => |answer| {
                if (!self.opened or answer.generation != self.generation or !self.inFlight()) return effect;
                const before = self.count;
                self.add(answer.page);
                self.phase = .ready;
                if (self.count == before) self.phase = self.more();
                effect.accepted = true;
            },
            .failure => |failure| {
                std.debug.assert(failure.status == .failed or failure.status == .building or failure.status == .unsupported);
                if (!self.opened or failure.generation != self.generation or !self.inFlight()) return effect;
                self.phase = switch (failure.status) {
                    .failed => .failed,
                    .building => .building,
                    .unsupported => .unsupported,
                    else => unreachable,
                };
                if (failure.status == .building) self.retry_at = failure.at_ms + 1000;
                effect.accepted = true;
            },
            .restart => |generation| if (self.opened and generation == self.generation) {
                self.phase = self.begin();
                effect.accepted = true;
            },
            .retry => if (self.opened) {
                self.phase = self.retry();
            },
            .take_work => {
                effect.work = self.work;
                self.work = null;
            },
            .take_target => {
                effect.target = self.target;
                self.target = null;
            },
            .interrupted => if (self.opened) {
                self.phase = self.begin();
            },
            .landing => |target| {
                self.landing_target = target;
            },
            .arrived => |session| if (self.landing_target) |target| {
                if (std.mem.eql(u8, &target.session, &session)) {
                    effect.target = target;
                    self.landing_target = null;
                }
            },
            .abandon_landing => {
                self.landing_target = null;
            },
            .poll => |poll| {
                if (poll.upgrading) {
                    effect.cancel = poll.busy;
                    if (self.pending != null and self.opened) self.phase = self.begin();
                    self.pending = null;
                    return effect;
                }
                if (self.work) |work| {
                    self.pending = work;
                    self.work = null;
                    effect.cancel = poll.busy;
                }
                if (!self.opened) {
                    self.pending = null;
                    effect.cancel = poll.busy;
                }
                if (self.opened and self.phase == .building and poll.at_ms >= self.retry_at) {
                    self.phase = self.retry();
                    self.retry_at = poll.at_ms + 1000;
                }
                if (self.pending == null) {
                    self.pending = self.work;
                    self.work = null;
                }
                if (!poll.busy) {
                    effect.work = self.pending;
                    self.pending = null;
                }
            },
        }
        return effect;
    }

    fn inFlight(self: *const Search) bool {
        return self.phase == .loading or self.phase == .paging;
    }

    fn reset(self: *Search) void {
        self.generation +%= 1;
        self.count = 0;
        self.seen_count = 0;
        self.limited = false;
        self.selected = null;
        self.next = null;
        self.catching_up = false;
    }

    fn begin(self: *Search) Phase {
        self.reset();
        self.target = null;
        self.pending = null;
        if (std.mem.trim(u8, self.query.slice(), " \t\r\n").len == 0) {
            self.work = null;
            return .idle;
        }
        self.work = .{ .generation = self.generation, .request = .{ .start = self.query } };
        return .loading;
    }

    fn more(self: *Search) Phase {
        if (self.inFlight() or self.work != null) return self.phase;
        const cursor = self.next orelse return self.phase;
        if (capacity - self.count < 16) {
            const selected = self.selected orelse return self.phase;
            if (selected < 16) return self.phase;
            std.mem.copyForwards(Row, self.rows[0 .. self.count - 16], self.rows[16..self.count]);
            self.count -= 16;
            self.selected = selected - 16;
        }
        self.work = .{ .generation = self.generation, .request = .{ .next = cursor } };
        return .paging;
    }

    fn retry(self: *Search) Phase {
        if (self.phase != .failed and self.phase != .building) return self.phase;
        self.work = .{ .generation = self.generation, .request = if (self.next) |cursor| .{ .next = cursor } else .{ .start = self.query } };
        return .loading;
    }

    fn add(self: *Search, page: Page) void {
        self.catching_up = page.catching_up;
        for (page.rows) |row| {
            var duplicate = false;
            for (self.seen[0..self.seen_count]) |prior| if (std.mem.eql(u8, &prior, &row.target.session)) {
                duplicate = true;
                break;
            };
            if (duplicate) continue;
            if (self.count == capacity) break;
            if (self.seen_count == session_limit) {
                self.limited = true;
                break;
            }
            self.seen[self.seen_count] = row.target.session;
            self.seen_count += 1;
            self.rows[self.count] = row;
            self.count += 1;
        }
        self.limited = self.limited or (self.seen_count == session_limit and page.next != null);
        self.next = if (self.limited) null else page.next;
        if (self.selected == null and self.count != 0) self.selected = 0;
    }
};

fn previous(query: []const u8, at: usize) usize {
    if (at == 0) return 0;
    var cursor = at - 1;
    while (cursor > 0 and query[cursor] & 0xc0 == 0x80) cursor -= 1;
    return cursor;
}

fn following(query: []const u8, at: usize) usize {
    if (at == query.len) return at;
    var cursor = at + 1;
    while (cursor < query.len and query[cursor] & 0xc0 == 0x80) cursor += 1;
    return cursor;
}

test "overview search says searching until the Host has nothing more, for every page shape" {
    const row: Row = .{ .target = .{ .session = "aaaaaa".*, .position = 1, .ordinal = 0 }, .label = null, .snippet = try Snippet.from("match"), .archived = false };
    const Case = struct { rows: []const Row, more: bool, status: Status, shown: usize, asks: bool };
    for ([_]Case{
        .{ .rows = &.{}, .more = true, .status = .loading, .shown = 0, .asks = true },
        .{ .rows = &.{}, .more = false, .status = .ready, .shown = 0, .asks = false },
        .{ .rows = &.{row}, .more = true, .status = .ready, .shown = 1, .asks = false },
        .{ .rows = &.{row}, .more = false, .status = .ready, .shown = 1, .asks = false },
    }) |case| {
        var search: Search = .{};
        _ = search.step(.{ .open = false });
        _ = search.step(.{ .text = "match" });
        const work = search.step(.take_work).work.?;
        try std.testing.expectEqual(Status.loading, search.presentation().?.status);
        const next: ?Cursor = if (case.more) try Cursor.from("next") else null;
        try std.testing.expect(search.step(.{ .page = .{ .generation = work.generation, .page = .{ .rows = case.rows, .next = next, .catching_up = false } } }).accepted);
        const shown = search.presentation().?;
        try std.testing.expectEqual(case.status, shown.status);
        try std.testing.expectEqual(case.shown, shown.rows.len);
        const asked = search.step(.take_work).work;
        try std.testing.expectEqual(case.asks, asked != null);
        if (asked) |continuation| {
            try std.testing.expect(search.step(.{ .page = .{ .generation = continuation.generation, .page = .{ .rows = &.{}, .next = null, .catching_up = false } } }).accepted);
            try std.testing.expectEqual(Status.ready, search.presentation().?.status);
            try std.testing.expectEqual(@as(usize, 0), search.presentation().?.rows.len);
        }
    }
}

test "overview search invalidates stale work and refreshes indexing snapshot" {
    var search: Search = .{};
    _ = search.step(.{ .open = true });
    _ = search.step(.{ .text = "old" });
    const old = search.step(.take_work).work.?;
    _ = search.step(.{ .key = .refresh });
    const fresh = search.step(.take_work).work.?;
    try std.testing.expect(fresh.generation != old.generation);
    try std.testing.expectEqualStrings("old", fresh.request.start.slice());
    try std.testing.expect(!search.step(.{ .page = .{ .generation = old.generation, .page = .{ .rows = &.{}, .next = null, .catching_up = false } } }).accepted);
    try std.testing.expect(search.step(.{ .page = .{ .generation = fresh.generation, .page = .{ .rows = &.{}, .next = null, .catching_up = true } } }).accepted);
    try std.testing.expect(search.presentation().?.catching_up);
    _ = search.step(.{ .key = .refresh });
    const refreshed = search.step(.take_work).work.?;
    try std.testing.expect(!search.presentation().?.catching_up);
    try std.testing.expect(search.step(.{ .page = .{ .generation = refreshed.generation, .page = .{ .rows = &.{}, .next = null, .catching_up = false } } }).accepted);
    try std.testing.expect(search.step(.close).focus_chat);
    try std.testing.expect(search.presentation() == null);
    try std.testing.expect(!search.step(.{ .page = .{ .generation = refreshed.generation, .page = .{ .rows = &.{}, .next = null, .catching_up = false } } }).accepted);
}

test "overview search keeps distinct sessions across evicted pages and caps results" {
    var search: Search = .{};
    _ = search.step(.{ .open = false });
    _ = search.step(.{ .text = "match" });
    var work = search.step(.take_work).work.?;
    var rows: [16]Row = undefined;
    var first: Row = undefined;
    for (0..session_limit / rows.len) |page| {
        for (&rows, 0..) |*row, index| {
            const n = page * rows.len + index;
            row.* = .{ .target = .{ .session = std.fmt.bytesToHex([_]u8{ @intCast(n >> 8), @truncate(n), 0 }, .lower), .position = n + 1, .ordinal = 0 }, .label = null, .snippet = try Snippet.from("match"), .archived = false };
        }
        if (page == 0) first = rows[0];
        try std.testing.expect(search.step(.{ .page = .{ .generation = work.generation, .page = .{ .rows = &rows, .next = try Cursor.from("next"), .catching_up = false } } }).accepted);
        if (page == 3) {
            _ = search.step(.{ .choose = .{ .generation = work.generation, .target = rows[15].target } });
            _ = search.step(.{ .viewport = .{ .top = 999, .height = 1 } });
            work = search.step(.take_work).work.?;
            try std.testing.expect(search.step(.{ .page = .{ .generation = work.generation, .page = .{ .rows = &.{first}, .next = try Cursor.from("next"), .catching_up = false } } }).accepted);
            try std.testing.expectEqual(@as(usize, 48), search.presentation().?.rows.len);
            work = search.step(.take_work).work.?;
        } else if (page + 1 < session_limit / rows.len) {
            _ = search.step(.{ .choose = .{ .generation = work.generation, .target = rows[15].target } });
            _ = search.step(.{ .viewport = .{ .top = 999, .height = 1 } });
            work = search.step(.take_work).work.?;
        }
    }
    try std.testing.expect(search.presentation().?.limited);
    _ = search.step(.{ .viewport = .{ .top = 999, .height = 1 } });
    try std.testing.expect(search.step(.take_work).work == null);
    _ = search.step(.{ .key = .refresh });
    try std.testing.expect(!search.presentation().?.limited);
}

test "overview search edits unicode and retries a failed continuation" {
    var search: Search = .{};
    _ = search.step(.{ .open = false });
    _ = search.step(.{ .text = "aéz" });
    _ = search.step(.{ .key = .left });
    _ = search.step(.{ .key = .backspace });
    try std.testing.expectEqualStrings("az", search.presentation().?.query);
    _ = search.step(.{ .text = "é" });
    const start = search.step(.take_work).work.?;
    try std.testing.expect(search.step(.{ .page = .{ .generation = start.generation, .page = .{ .rows = &.{}, .next = try Cursor.from("next"), .catching_up = false } } }).accepted);
    const next = search.step(.take_work).work.?;
    try std.testing.expect(search.step(.{ .failure = .{ .generation = next.generation, .status = .building, .at_ms = 500 } }).accepted);
    try std.testing.expect(search.step(.{ .poll = .{ .busy = false, .upgrading = false, .at_ms = 1499 } }).work == null);
    const retry = search.step(.{ .poll = .{ .busy = false, .upgrading = false, .at_ms = 1500 } }).work.?;
    try std.testing.expectEqualStrings("next", retry.request.next.slice());
}

test "overview search supersedes queued worker work" {
    var search: Search = .{};
    _ = search.step(.{ .open = false });
    _ = search.step(.{ .text = "old" });
    try std.testing.expect(search.step(.{ .poll = .{ .busy = true, .upgrading = false, .at_ms = 0 } }).cancel);
    _ = search.step(.{ .key = .home });
    _ = search.step(.{ .text = "new " });
    const next = search.step(.{ .poll = .{ .busy = false, .upgrading = false, .at_ms = 0 } }).work.?;
    try std.testing.expectEqualStrings("new old", next.request.start.slice());
}

test "overview search keeps the selected target when paging evicts rows" {
    var search: Search = .{};
    _ = search.step(.{ .open = false });
    _ = search.step(.{ .text = "match" });
    const work = search.step(.take_work).work.?;
    var rows: [capacity]Row = undefined;
    for (&rows, 0..) |*row, index| {
        row.* = .{ .target = .{ .session = std.fmt.bytesToHex([_]u8{ @intCast(index), 0, 0 }, .lower), .position = index + 1, .ordinal = 0 }, .label = null, .snippet = try Snippet.from("match"), .archived = false };
    }
    try std.testing.expect(search.step(.{ .page = .{ .generation = work.generation, .page = .{ .rows = &rows, .next = try Cursor.from("next"), .catching_up = false } } }).accepted);
    _ = search.step(.{ .viewport = .{ .top = 999, .height = 1 } });
    try std.testing.expect(search.step(.take_work).work == null);
    _ = search.step(.{ .choose = .{ .generation = work.generation, .target = rows[63].target } });
    try std.testing.expectEqual(rows[63].target, search.step(.take_target).target.?);
    _ = search.step(.{ .viewport = .{ .top = 999, .height = 1 } });
    try std.testing.expect(search.step(.take_work).work != null);
    const shown = search.presentation().?;
    try std.testing.expectEqual(@as(usize, 48), shown.rows.len);
    try std.testing.expectEqual(rows[63].target, shown.rows[shown.selected.?].target);
}

test "overview search rejects an obsolete drawn result rather than opening a newer witness" {
    var search: Search = .{};
    _ = search.step(.{ .open = false });
    _ = search.step(.{ .text = "match" });
    const first = search.step(.take_work).work.?;
    var row: Row = .{ .target = .{ .session = "aaaaaa".*, .position = 1, .ordinal = 0 }, .label = null, .snippet = try Snippet.from("match"), .archived = false };
    _ = search.step(.{ .page = .{ .generation = first.generation, .page = .{ .rows = &.{row}, .next = null, .catching_up = false } } });
    const drawn: Choice = .{ .generation = first.generation, .target = row.target };
    _ = search.step(.{ .key = .refresh });
    const second = search.step(.take_work).work.?;
    row.target.position = 2;
    _ = search.step(.{ .page = .{ .generation = second.generation, .page = .{ .rows = &.{row}, .next = null, .catching_up = false } } });
    _ = search.step(.{ .choose = drawn });
    try std.testing.expect(search.step(.take_target).target == null);
    _ = search.step(.{ .choose = .{ .generation = second.generation, .target = row.target } });
    try std.testing.expectEqual(row.target, search.step(.take_target).target.?);
}
