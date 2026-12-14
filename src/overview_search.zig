const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;
const Reference = @import("change_ring.zig").Id;

pub const Query = Bounded(256);
pub const placeholder = "Search chat names, messages and tools";
pub const Cursor = Bounded(512);
pub const Label = Bounded(@import("tool_presentation.zig").max_label_bytes);
pub const Snippet = Bounded(160);
pub const capacity = 64;
pub const session_limit = 1024;

pub const Activity = struct { position: u64, ordinal: u64 };

pub const Target = struct {
    session: Reference,
    position: u64,
    ordinal: u64,
};

pub const Destination = union(enum) {
    session: Reference,
    match: Target,

    pub fn chat(self: Destination) Reference {
        return switch (self) {
            .session => |ref| ref,
            .match => |target| target.session,
        };
    }

    pub fn activity(self: Destination) ?Activity {
        return switch (self) {
            .session => null,
            .match => |target| .{ .position = target.position, .ordinal = target.ordinal },
        };
    }
};

pub const Row = struct {
    target: Target,
    label: ?Label,
    snippet: Snippet,
    highlights: @import("session_search.zig").Highlights = .{},
    kind: enum { user, assistant, call, label } = .user,
    archived: bool,

    pub fn destination(self: *const Row) Destination {
        return switch (self.kind) {
            .label => .{ .session = self.target.session },
            .user, .assistant, .call => .{ .match = self.target },
        };
    }
};

pub const Choice = struct { generation: u64, target: Target };

pub const Page = struct {
    rows: []const Row,
    next: ?Cursor,
    catching_up: bool,
};

pub const Status = enum { idle, loading, ready, building, failed, unsupported };

pub const Answer = union(enum) { ready: Page, building, unsupported, restart, failed };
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

    pub fn notice(self: Presentation) ?[]const u8 {
        if (self.rows.len == 0) return null;
        if (self.limited) return "Limit: 1024 sessions";
        if (self.catching_up) return "Indexing · ctrl+r refresh";
        return null;
    }

    pub fn lineOf(self: Presentation, index: usize) usize {
        return index + @intFromBool(self.notice() != null);
    }

    pub fn lineCount(self: Presentation) usize {
        return @max(1, self.lineOf(self.rows.len));
    }
};

pub const Action = enum { previous, next, enter, refresh };

pub const Event = union(enum) {
    open: bool,
    close,
    typed: struct { text: []const u8, cursor: usize },
    key: Action,
    choose: Choice,
    viewport: struct { top: usize, height: usize },
    answered: struct { work: Work, answer: Answer, at_ms: u64 = 0, upgrading: bool = false },
    retry,
    take_work,
    take_target,
    supersede_activation,
    poll: struct { busy: bool, upgrading: bool, at_ms: u64 },
    interrupted,
};

pub const Effect = struct {
    accepted: bool = false,
    focus_chat: bool = false,
    follow: bool = false,
    work: ?Work = null,
    target: ?Destination = null,
    cancel: bool = false,
};

pub const Search = struct {
    const Activation = union(enum) { none, waiting, ready: Destination };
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
    rows_generation: u64 = 0,
    catching_up: bool = false,
    work: ?Work = null,
    pending: ?Work = null,
    activation: Activation = .none,
    retry_at: u64 = 0,

    pub fn presentation(self: *const Search) ?Presentation {
        if (!self.opened) return null;
        return .{
            .generation = self.rows_generation,
            .query = self.query.slice(),
            .cursor = self.cursor,
            .rows = self.rows[0..self.count],
            .selected = self.selected,
            .status = switch (self.phase) {
                .idle => .idle,
                .loading => .loading,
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
                self.generation +%= 1;
                self.reset();
                self.phase = .idle;
                self.work = null;
                self.pending = null;
                self.activation = .none;
            },
            .typed => |typed| {
                if (!self.opened or typed.text.len > self.query.bytes.len or typed.cursor > typed.text.len or !std.unicode.utf8ValidateSlice(typed.text)) return effect;
                self.cursor = typed.cursor;
                if (std.mem.eql(u8, self.query.slice(), typed.text)) return effect;
                self.query.set(typed.text) catch unreachable;
                self.activation = .none;
                self.phase = self.begin();
                effect.follow = true;
            },
            .key => |key| {
                if (!self.opened) return effect;
                switch (key) {
                    .previous, .next => {
                        if (self.count != 0) {
                            const index = self.selected orelse 0;
                            self.selected = if (key == .previous) (if (index == 0) self.count - 1 else index - 1) else (index + 1) % self.count;
                            if (self.selected.? + 4 >= self.count) self.phase = self.more();
                        }
                        effect.follow = true;
                    },
                    .enter => {
                        if (self.selected == null) self.phase = self.retry();
                        self.activation = self.selection();
                    },
                    .refresh => {
                        self.activation = .none;
                        self.phase = self.begin();
                        effect.follow = true;
                    },
                }
            },
            .choose => |choice| if (self.opened and choice.generation == self.generation and choice.generation == self.rows_generation) {
                for (self.rows[0..self.count], 0..) |row, index| {
                    if (std.meta.eql(row.target, choice.target)) {
                        self.selected = index;
                        self.activation = self.selection();
                        effect.follow = true;
                        break;
                    }
                }
            },
            .viewport => |viewport| if (self.opened and viewport.top + viewport.height + 4 >= self.presentation().?.lineCount()) {
                self.phase = self.more();
            },
            .answered => |answered| {
                if (answered.upgrading) return self.step(.interrupted);
                if (!self.opened or answered.work.generation != self.generation) return effect;
                if (answered.answer != .restart and !self.inFlight()) return effect;
                if (answered.answer != .restart and self.rows_generation != self.generation) self.reset();
                switch (answered.answer) {
                    .restart => _ = self.step(.interrupted),
                    .ready => |page| {
                        const before = self.count;
                        self.add(page);
                        self.phase = .ready;
                        if (self.count == before) self.phase = self.more();
                    },
                    .building => {
                        self.phase = .building;
                        self.retry_at = answered.at_ms + 1000;
                    },
                    .unsupported => self.phase = .unsupported,
                    .failed => self.phase = .failed,
                }
                if (self.activation == .waiting) self.activation = self.selection();
                effect.accepted = true;
            },
            .retry => if (self.opened) {
                self.phase = self.retry();
            },
            .take_work => {
                effect.work = self.work;
                self.work = null;
            },
            .supersede_activation => self.activation = .none,
            .take_target => if (self.activation == .ready) {
                effect.target = self.activation.ready;
                self.activation = .none;
            },
            .interrupted => if (self.opened) {
                if (self.activation == .ready) self.activation = .none;
                self.phase = self.begin();
            },
            .poll => |poll| {
                if (poll.upgrading) {
                    effect.cancel = poll.busy;
                    if (self.pending != null) _ = self.step(.interrupted);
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

    fn selection(self: *const Search) Activation {
        if (self.rows_generation == self.generation) {
            if (self.selected) |index| return .{ .ready = self.rows[index].destination() };
        }
        return if (self.inFlight() or self.phase == .building) .waiting else .none;
    }

    fn inFlight(self: *const Search) bool {
        return self.phase == .loading or self.phase == .paging;
    }

    fn reset(self: *Search) void {
        self.rows_generation = self.generation;
        self.count = 0;
        self.seen_count = 0;
        self.limited = false;
        self.selected = null;
        self.next = null;
        self.catching_up = false;
    }

    fn begin(self: *Search) Phase {
        self.generation +%= 1;
        self.next = null;
        self.pending = null;
        if (std.mem.trim(u8, self.query.slice(), " \t\r\n").len == 0) {
            self.reset();
            self.work = null;
            return .idle;
        }
        if (self.count == 0) self.reset();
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

pub fn oneLine(text: []u8) bool {
    var changed = false;
    for (text) |*byte| if (byte.* == '\n' or byte.* == '\r' or byte.* == '\t') {
        byte.* = ' ';
        changed = true;
    };
    return changed;
}

pub const Press = enum {
    paste_edge,
    close,
    step,
    app,
    focus,
    text,
    key,
    other,
};

pub const Arrival = struct { open: bool, owns: bool, press: Press, pasted: bool };

pub const Route = union(enum) {
    app,
    search: enum { swallow, app },
};

pub fn route(arrival: Arrival) Route {
    if (!arrival.open) return .app;
    switch (arrival.press) {
        .other => return .app,
        .paste_edge => return if (arrival.owns) .{ .search = .swallow } else .app,
        .close, .step => {},
        .app, .focus, .text, .key => if (!arrival.owns) return .app,
    }
    return .{ .search = if (arrival.press == .app and !arrival.pasted) .app else .swallow };
}

pub const Take = enum {
    close,
    decline,
    edit,
    edit_key,
};

pub fn take(press: Press, pasted: bool) Take {
    if (pasted) return .edit;
    return switch (press) {
        .close => .close,
        .focus => .decline,
        .step, .app, .key => .edit_key,
        .paste_edge, .text, .other => .edit,
    };
}

fn typedAll(comptime text: []const u8) Event {
    return .{ .typed = .{ .text = text, .cursor = text.len } };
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
        _ = search.step(typedAll("match"));
        const work = search.step(.take_work).work.?;
        try std.testing.expectEqual(Status.loading, search.presentation().?.status);
        const next: ?Cursor = if (case.more) try Cursor.from("next") else null;
        try std.testing.expect(search.step(.{ .answered = .{ .work = work, .answer = .{ .ready = .{ .rows = case.rows, .next = next, .catching_up = false } } } }).accepted);
        const shown = search.presentation().?;
        try std.testing.expectEqual(case.status, shown.status);
        try std.testing.expectEqual(case.shown, shown.rows.len);
        const asked = search.step(.take_work).work;
        try std.testing.expectEqual(case.asks, asked != null);
        if (asked) |continuation| {
            try std.testing.expect(search.step(.{ .answered = .{ .work = continuation, .answer = .{ .ready = .{ .rows = &.{}, .next = null, .catching_up = false } } } }).accepted);
            try std.testing.expectEqual(Status.ready, search.presentation().?.status);
            try std.testing.expectEqual(@as(usize, 0), search.presentation().?.rows.len);
        }
    }
}

test "typing keeps the last query's rows on screen until the new query's first answer replaces them" {
    const old: Row = .{ .target = .{ .session = "aaaaaa".*, .position = 1, .ordinal = 0 }, .label = null, .snippet = try Snippet.from("chief"), .archived = false };
    const new: Row = .{ .target = .{ .session = "bbbbbb".*, .position = 2, .ordinal = 0 }, .label = null, .snippet = try Snippet.from("chief of"), .archived = false };
    const Case = struct { typed: []const u8, answer: ?Answer, status: Status, shown: []const Row };
    for ([_]Case{
        .{ .typed = "chief o", .answer = null, .status = .loading, .shown = &.{old} },
        .{ .typed = "chief o", .answer = .restart, .status = .loading, .shown = &.{old} },
        .{ .typed = "chief o", .answer = .{ .ready = .{ .rows = &.{new}, .next = null, .catching_up = false } }, .status = .ready, .shown = &.{new} },
        .{ .typed = "chief o", .answer = .{ .ready = .{ .rows = &.{}, .next = null, .catching_up = false } }, .status = .ready, .shown = &.{} },
        .{ .typed = "chief o", .answer = .{ .ready = .{ .rows = &.{}, .next = try Cursor.from("more"), .catching_up = false } }, .status = .loading, .shown = &.{} },
        .{ .typed = "chief o", .answer = .building, .status = .building, .shown = &.{} },
        .{ .typed = "chief o", .answer = .failed, .status = .failed, .shown = &.{} },
        .{ .typed = "chief o", .answer = .unsupported, .status = .unsupported, .shown = &.{} },
        .{ .typed = " ", .answer = null, .status = .idle, .shown = &.{} },
    }) |case| {
        var search: Search = .{};
        _ = search.step(.{ .open = false });
        _ = search.step(typedAll("chief"));
        const first = search.step(.take_work).work.?;
        _ = search.step(.{ .answered = .{ .work = first, .answer = .{ .ready = .{ .rows = &.{old}, .next = try Cursor.from("older"), .catching_up = false } } } });
        _ = search.step(.{ .typed = .{ .text = case.typed, .cursor = case.typed.len } });
        const work = search.step(.take_work).work;
        try std.testing.expectEqual(case.status != .idle, work != null);
        if (case.answer) |answer| try std.testing.expect(search.step(.{ .answered = .{ .work = work.?, .answer = answer } }).accepted);
        const shown = search.presentation().?;
        try std.testing.expectEqual(case.status, shown.status);
        try std.testing.expectEqual(case.shown.len, shown.rows.len);
        for (case.shown, shown.rows) |want, got| try std.testing.expectEqual(want.target, got.target);
        try std.testing.expectEqual(@as(?usize, if (case.shown.len == 0) null else 0), shown.selected);
        if (case.answer == null) {
            _ = search.step(.{ .viewport = .{ .top = 999, .height = 1 } });
            try std.testing.expect(search.step(.take_work).work == null);
        }
    }
}

test "each worker answer settles a search only while its work is current, and an upgrade asks again" {
    const answers = [_]Answer{ .{ .ready = .{ .rows = &.{}, .next = null, .catching_up = false } }, .building, .unsupported, .failed, .restart };
    const settled = [_]Status{ .ready, .building, .unsupported, .failed, .loading };
    const When = enum { in_flight, stale, settled_already, closed, upgrading };
    for (answers, settled) |answer, status| for (std.enums.values(When)) |arrival| {
        var search: Search = .{};
        _ = search.step(.{ .open = false });
        _ = search.step(typedAll("q"));
        var work = search.step(.take_work).work.?;
        switch (arrival) {
            .in_flight, .upgrading => {},
            .stale => work.generation +%= 1,
            .settled_already => _ = search.step(.{ .answered = .{ .work = work, .answer = .failed } }),
            .closed => _ = search.step(.close),
        }
        const before = search.presentation();
        const effect = search.step(.{ .answered = .{ .work = work, .answer = answer, .at_ms = 10, .upgrading = arrival == .upgrading } });
        const takes = arrival == .in_flight or (arrival == .settled_already and answer == .restart);
        try std.testing.expectEqual(takes, effect.accepted);
        const now = search.presentation() orelse {
            try std.testing.expect(arrival == .closed);
            continue;
        };
        const expected: Status = if (takes) status else if (arrival == .upgrading) .loading else before.?.status;
        try std.testing.expectEqual(expected, now.status);
        const again = search.step(.take_work).work;
        try std.testing.expectEqual((takes and answer == .restart) or arrival == .upgrading, again != null and again.?.request == .start and again.?.generation != work.generation);
    };
}

test "overview search invalidates stale work and refreshes indexing snapshot" {
    var search: Search = .{};
    _ = search.step(.{ .open = true });
    _ = search.step(typedAll("old"));
    const old = search.step(.take_work).work.?;
    _ = search.step(.{ .key = .refresh });
    const fresh = search.step(.take_work).work.?;
    try std.testing.expect(fresh.generation != old.generation);
    try std.testing.expectEqualStrings("old", fresh.request.start.slice());
    try std.testing.expect(!search.step(.{ .answered = .{ .work = old, .answer = .{ .ready = .{ .rows = &.{}, .next = null, .catching_up = false } } } }).accepted);
    try std.testing.expect(search.step(.{ .answered = .{ .work = fresh, .answer = .{ .ready = .{ .rows = &.{}, .next = null, .catching_up = true } } } }).accepted);
    try std.testing.expect(search.presentation().?.catching_up);
    _ = search.step(.{ .key = .refresh });
    const refreshed = search.step(.take_work).work.?;
    try std.testing.expect(!search.presentation().?.catching_up);
    try std.testing.expect(search.step(.{ .answered = .{ .work = refreshed, .answer = .{ .ready = .{ .rows = &.{}, .next = null, .catching_up = false } } } }).accepted);
    try std.testing.expect(search.step(.close).focus_chat);
    try std.testing.expect(search.presentation() == null);
    try std.testing.expect(!search.step(.{ .answered = .{ .work = refreshed, .answer = .{ .ready = .{ .rows = &.{}, .next = null, .catching_up = false } } } }).accepted);
}

test "overview search keeps distinct sessions across evicted pages and caps results" {
    var search: Search = .{};
    _ = search.step(.{ .open = false });
    _ = search.step(typedAll("match"));
    var work = search.step(.take_work).work.?;
    var rows: [16]Row = undefined;
    var first: Row = undefined;
    for (0..session_limit / rows.len) |page| {
        for (&rows, 0..) |*row, index| {
            const n = page * rows.len + index;
            row.* = .{ .target = .{ .session = std.fmt.bytesToHex([_]u8{ @intCast(n >> 8), @truncate(n), 0 }, .lower), .position = n + 1, .ordinal = 0 }, .label = null, .snippet = try Snippet.from("match"), .archived = false };
        }
        if (page == 0) first = rows[0];
        try std.testing.expect(search.step(.{ .answered = .{ .work = work, .answer = .{ .ready = .{ .rows = &rows, .next = try Cursor.from("next"), .catching_up = false } } } }).accepted);
        if (page == 3) {
            _ = search.step(.{ .choose = .{ .generation = work.generation, .target = rows[15].target } });
            _ = search.step(.{ .viewport = .{ .top = 999, .height = 1 } });
            work = search.step(.take_work).work.?;
            try std.testing.expect(search.step(.{ .answered = .{ .work = work, .answer = .{ .ready = .{ .rows = &.{first}, .next = try Cursor.from("next"), .catching_up = false } } } }).accepted);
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
    try std.testing.expect(search.presentation().?.limited);
    const refreshed = search.step(.take_work).work.?;
    try std.testing.expect(search.step(.{ .answered = .{ .work = refreshed, .answer = .{ .ready = .{ .rows = &.{first}, .next = null, .catching_up = false } } } }).accepted);
    try std.testing.expect(!search.presentation().?.limited);
    try std.testing.expectEqual(@as(usize, 1), search.presentation().?.rows.len);
}

test "overview search edits unicode and retries a failed continuation" {
    var search: Search = .{};
    _ = search.step(.{ .open = false });
    _ = search.step(typedAll("aéz"));
    _ = search.step(.{ .typed = .{ .text = "az", .cursor = 1 } });
    try std.testing.expectEqualStrings("az", search.presentation().?.query);
    try std.testing.expectEqual(@as(usize, 1), search.presentation().?.cursor);
    _ = search.step(.{ .typed = .{ .text = "aéz", .cursor = 3 } });
    const start = search.step(.take_work).work.?;
    try std.testing.expect(search.step(.{ .answered = .{ .work = start, .answer = .{ .ready = .{ .rows = &.{}, .next = try Cursor.from("next"), .catching_up = false } } } }).accepted);
    const next = search.step(.take_work).work.?;
    try std.testing.expect(search.step(.{ .answered = .{ .work = next, .answer = .building, .at_ms = 500 } }).accepted);
    try std.testing.expect(search.step(.{ .poll = .{ .busy = false, .upgrading = false, .at_ms = 1499 } }).work == null);
    const retry = search.step(.{ .poll = .{ .busy = false, .upgrading = false, .at_ms = 1500 } }).work.?;
    try std.testing.expectEqualStrings("next", retry.request.next.slice());
}

test "overview search supersedes queued worker work" {
    var search: Search = .{};
    _ = search.step(.{ .open = false });
    _ = search.step(typedAll("old"));
    try std.testing.expect(search.step(.{ .poll = .{ .busy = true, .upgrading = false, .at_ms = 0 } }).cancel);
    _ = search.step(.{ .typed = .{ .text = "new old", .cursor = 4 } });
    const next = search.step(.{ .poll = .{ .busy = false, .upgrading = false, .at_ms = 0 } }).work.?;
    try std.testing.expectEqualStrings("new old", next.request.start.slice());
}

test "overview search keeps the selected target when paging evicts rows" {
    var search: Search = .{};
    _ = search.step(.{ .open = false });
    _ = search.step(typedAll("match"));
    const work = search.step(.take_work).work.?;
    var rows: [capacity]Row = undefined;
    for (&rows, 0..) |*row, index| {
        row.* = .{ .target = .{ .session = std.fmt.bytesToHex([_]u8{ @intCast(index), 0, 0 }, .lower), .position = index + 1, .ordinal = 0 }, .label = null, .snippet = try Snippet.from("match"), .archived = false };
    }
    try std.testing.expect(search.step(.{ .answered = .{ .work = work, .answer = .{ .ready = .{ .rows = &rows, .next = try Cursor.from("next"), .catching_up = true } } } }).accepted);
    _ = search.step(.{ .viewport = .{ .top = 999, .height = 1 } });
    try std.testing.expect(search.step(.take_work).work == null);
    _ = search.step(.{ .choose = .{ .generation = work.generation, .target = rows[63].target } });
    try std.testing.expectEqual(rows[63].destination(), search.step(.take_target).target.?);
    _ = search.step(.{ .viewport = .{ .top = 50, .height = 10 } });
    try std.testing.expect(search.step(.take_work).work == null);
    _ = search.step(.{ .viewport = .{ .top = 51, .height = 10 } });
    try std.testing.expect(search.step(.take_work).work != null);
    const shown = search.presentation().?;
    try std.testing.expectEqual(@as(usize, 48), shown.rows.len);
    try std.testing.expectEqual(rows[63].target, shown.rows[shown.selected.?].target);
}

test "search Enter waits for the first match of this query only, even across empty pages" {
    const old: Row = .{ .target = .{ .session = "aaaaaa".*, .position = 1, .ordinal = 0 }, .label = null, .snippet = try Snippet.from("red"), .archived = false };
    const fresh: Row = .{ .target = .{ .session = "bbbbbb".*, .position = 2, .ordinal = 1 }, .label = null, .snippet = try Snippet.from("red kite"), .archived = false };
    const Outcome = enum { match, empty, more, edit, close, refresh, failed, unsupported, restart, building, superseded };
    for ([_]bool{ false, true }) |retained| for (std.enums.values(Outcome)) |outcome| {
        var search: Search = .{};
        _ = search.step(.{ .open = false });
        if (retained) {
            _ = search.step(typedAll("red"));
            const first = search.step(.take_work).work.?;
            _ = search.step(.{ .answered = .{ .work = first, .answer = .{ .ready = .{ .rows = &.{old}, .next = null, .catching_up = false } } } });
        }
        _ = search.step(typedAll("red k"));
        var work = search.step(.take_work).work.?;
        _ = search.step(.{ .key = .enter });
        try std.testing.expect(search.step(.take_target).target == null);
        switch (outcome) {
            .match => {},
            .superseded => _ = search.step(.supersede_activation),
            .edit, .close, .refresh => {
                if (outcome == .close) {
                    _ = search.step(.close);
                    _ = search.step(.{ .open = false });
                }
                _ = search.step(if (outcome == .refresh) .{ .key = .refresh } else typedAll("red kite"));
                try std.testing.expect(!search.step(.{ .answered = .{ .work = work, .answer = .{ .ready = .{ .rows = &.{fresh}, .next = null, .catching_up = false } } } }).accepted);
                work = search.step(.take_work).work.?;
            },
            else => {
                const answer: Answer = switch (outcome) {
                    .empty, .more => .{ .ready = .{ .rows = &.{}, .next = if (outcome == .more) try Cursor.from("next") else null, .catching_up = false } },
                    .failed => .failed,
                    .unsupported => .unsupported,
                    .restart => .restart,
                    .building => .building,
                    else => unreachable,
                };
                _ = search.step(.{ .answered = .{ .work = work, .answer = answer } });
                try std.testing.expect(search.step(.take_target).target == null);
                switch (outcome) {
                    .empty, .unsupported => _ = search.step(.{ .answered = .{ .work = work, .answer = .restart } }),
                    .failed, .building => _ = search.step(.retry),
                    else => {},
                }
                work = search.step(.take_work).work.?;
            },
        }
        _ = search.step(.{ .answered = .{ .work = work, .answer = .{ .ready = .{ .rows = &.{fresh}, .next = null, .catching_up = false } } } });
        const target = search.step(.take_target).target;
        switch (outcome) {
            .match, .more, .restart, .building => try std.testing.expectEqualDeep(@as(?Destination, .{ .match = fresh.target }), target),
            else => try std.testing.expect(target == null),
        }
        try std.testing.expect(search.step(.take_target).target == null);
    };
}

test "a click drawn during refinement cannot open a retained row even if it also matches the new query" {
    var search: Search = .{};
    _ = search.step(.{ .open = false });
    _ = search.step(typedAll("red"));
    const first = search.step(.take_work).work.?;
    const row: Row = .{ .target = .{ .session = "aaaaaa".*, .position = 1, .ordinal = 0 }, .label = null, .snippet = try Snippet.from("red kite"), .archived = false };
    const page: Page = .{ .rows = &.{row}, .next = null, .catching_up = false };
    _ = search.step(.{ .answered = .{ .work = first, .answer = .{ .ready = page } } });
    _ = search.step(typedAll("red k"));
    const second = search.step(.take_work).work.?;
    const drawn: Choice = .{ .generation = search.presentation().?.generation, .target = row.target };
    _ = search.step(.{ .choose = drawn });
    try std.testing.expect(search.step(.take_target).target == null);
    _ = search.step(.{ .answered = .{ .work = second, .answer = .{ .ready = page } } });
    _ = search.step(.{ .choose = drawn });
    try std.testing.expect(search.step(.take_target).target == null);
}

test "overview search rejects an obsolete drawn result rather than opening a newer witness" {
    var search: Search = .{};
    _ = search.step(.{ .open = false });
    _ = search.step(typedAll("match"));
    const first = search.step(.take_work).work.?;
    var row: Row = .{ .target = .{ .session = "aaaaaa".*, .position = 1, .ordinal = 0 }, .label = null, .snippet = try Snippet.from("match"), .archived = false };
    _ = search.step(.{ .answered = .{ .work = first, .answer = .{ .ready = .{ .rows = &.{row}, .next = null, .catching_up = false } } } });
    const drawn: Choice = .{ .generation = first.generation, .target = row.target };
    _ = search.step(.{ .key = .refresh });
    const second = search.step(.take_work).work.?;
    row.target.position = 2;
    _ = search.step(.{ .answered = .{ .work = second, .answer = .{ .ready = .{ .rows = &.{row}, .next = null, .catching_up = false } } } });
    _ = search.step(.{ .choose = drawn });
    try std.testing.expect(search.step(.take_target).target == null);
    _ = search.step(.{ .choose = .{ .generation = second.generation, .target = row.target } });
    try std.testing.expectEqual(row.destination(), search.step(.take_target).target.?);
}

test "overview search arrows only move the highlight; Enter or a click names the hit to open" {
    var rows: [3]Row = undefined;
    for (&rows, 0..) |*row, index| {
        row.* = .{ .target = .{ .session = std.fmt.bytesToHex([_]u8{ @intCast(index), 0, 0 }, .lower), .position = index + 1, .ordinal = 0 }, .label = null, .snippet = try Snippet.from("match"), .archived = false };
    }
    const Open = enum { none, enter, click };
    for ([_]Action{ .previous, .next }) |direction| for (1..5) |moves| for (std.enums.values(Open)) |open| {
        var search: Search = .{};
        _ = search.step(.{ .open = false });
        _ = search.step(typedAll("match"));
        const work = search.step(.take_work).work.?;
        _ = search.step(.{ .answered = .{ .work = work, .answer = .{ .ready = .{ .rows = &rows, .next = null, .catching_up = false } } } });
        for (0..moves) |_| _ = search.step(.{ .key = direction });
        try std.testing.expect(search.step(.take_target).target == null);
        const at = search.presentation().?.selected.?;
        switch (open) {
            .none => try std.testing.expect(search.step(.take_target).target == null),
            .enter => {
                _ = search.step(.{ .key = .enter });
                try std.testing.expectEqual(rows[at].destination(), search.step(.take_target).target.?);
            },
            .click => {
                _ = search.step(.{ .choose = .{ .generation = work.generation, .target = rows[0].target } });
                try std.testing.expectEqual(rows[0].destination(), search.step(.take_target).target.?);
            },
        }
    };
}

test "while search is open it takes the list's keys, and leaves only the app's own keys and focus moves to the app" {
    const Case = struct { arrival: Arrival, route: Route, take: Take };
    for ([_]Case{
        .{ .arrival = .{ .open = false, .owns = true, .press = .key, .pasted = false }, .route = .app, .take = .edit_key },
        .{ .arrival = .{ .open = false, .owns = true, .press = .close, .pasted = false }, .route = .app, .take = .close },
        .{ .arrival = .{ .open = true, .owns = true, .press = .key, .pasted = false }, .route = .{ .search = .swallow }, .take = .edit_key },
        .{ .arrival = .{ .open = true, .owns = true, .press = .text, .pasted = false }, .route = .{ .search = .swallow }, .take = .edit },
        .{ .arrival = .{ .open = true, .owns = true, .press = .app, .pasted = false }, .route = .{ .search = .app }, .take = .edit_key },
        .{ .arrival = .{ .open = true, .owns = true, .press = .app, .pasted = true }, .route = .{ .search = .swallow }, .take = .edit },
        .{ .arrival = .{ .open = true, .owns = true, .press = .focus, .pasted = false }, .route = .{ .search = .swallow }, .take = .decline },
        .{ .arrival = .{ .open = true, .owns = true, .press = .focus, .pasted = true }, .route = .{ .search = .swallow }, .take = .edit },
        .{ .arrival = .{ .open = true, .owns = true, .press = .close, .pasted = false }, .route = .{ .search = .swallow }, .take = .close },
        .{ .arrival = .{ .open = true, .owns = true, .press = .close, .pasted = true }, .route = .{ .search = .swallow }, .take = .edit },
        .{ .arrival = .{ .open = true, .owns = true, .press = .paste_edge, .pasted = false }, .route = .{ .search = .swallow }, .take = .edit },
        .{ .arrival = .{ .open = true, .owns = true, .press = .other, .pasted = false }, .route = .app, .take = .edit },
        .{ .arrival = .{ .open = true, .owns = false, .press = .close, .pasted = false }, .route = .{ .search = .swallow }, .take = .close },
        .{ .arrival = .{ .open = true, .owns = false, .press = .step, .pasted = false }, .route = .{ .search = .swallow }, .take = .edit_key },
        .{ .arrival = .{ .open = true, .owns = false, .press = .key, .pasted = false }, .route = .app, .take = .edit_key },
        .{ .arrival = .{ .open = true, .owns = false, .press = .text, .pasted = false }, .route = .app, .take = .edit },
        .{ .arrival = .{ .open = true, .owns = false, .press = .app, .pasted = false }, .route = .app, .take = .edit_key },
        .{ .arrival = .{ .open = true, .owns = false, .press = .paste_edge, .pasted = false }, .route = .app, .take = .edit },
    }) |case| {
        errdefer std.debug.print("case {any}\n", .{case.arrival});
        try std.testing.expectEqualDeep(case.route, route(case.arrival));
        try std.testing.expectEqual(case.take, take(case.arrival.press, case.arrival.pasted));
    }
}
