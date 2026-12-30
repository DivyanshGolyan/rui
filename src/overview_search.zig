const std = @import("std");
const Bounded = @import("bounded.zig").Bounded;
const Reference = @import("change_ring.zig").Id;

pub const Query = Bounded(256);
pub const placeholder = "Search chat names, messages and tools";
pub const Cursor = Bounded(512);
pub const Label = Bounded(@import("tool_presentation.zig").max_label_bytes);
pub const Snippet = Bounded(160);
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
pub const Viewport = struct { generation: u64, end: usize };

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
    more_below: bool,
};

pub const Action = enum { previous, next, enter, refresh };

pub const ActivationFacts = struct {
    main: bool,
    pasting: bool,
    upgrading: bool,
    presented: bool,
    switching: bool,

    fn permitted(self: ActivationFacts) bool {
        return self.main and !self.pasting and !self.upgrading and (self.presented or self.switching);
    }
};

pub const Event = union(enum) {
    open: bool,
    close,
    typed: struct { text: []const u8, cursor: usize },
    key: Action,
    choose: Choice,
    viewport: Viewport,
    answered: struct { work: Work, answer: Answer, at_ms: u64 = 0, upgrading: bool = false },
    retry,
    take_work,
    take_target: ActivationFacts,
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
    rows: std.ArrayList(Row) = .empty,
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

    pub fn deinit(self: *Search, allocator: std.mem.Allocator) void {
        self.rows.deinit(allocator);
    }

    pub fn deadline(self: *const Search) ?u64 {
        return if (self.opened and self.phase == .building) self.retry_at else null;
    }

    pub fn presentation(self: *const Search) ?Presentation {
        if (!self.opened) return null;
        return .{
            .generation = self.rows_generation,
            .query = self.query.slice(),
            .cursor = self.cursor,
            .rows = self.rows.items,
            .selected = self.selected,
            .status = switch (self.phase) {
                .idle => .idle,
                .loading => .loading,
                .paging => if (self.rows.items.len == 0) .loading else .ready,
                .ready => .ready,
                .building => .building,
                .failed => .failed,
                .unsupported => .unsupported,
            },
            .catching_up = self.catching_up,
            .limited = self.limited,
            .more_below = self.next != null and self.rows.items.len != 0,
        };
    }

    pub fn step(self: *Search, event: Event) Effect {
        return self.stepWithAllocator(std.testing.allocator, event);
    }

    pub fn stepWithAllocator(self: *Search, allocator: std.mem.Allocator, event: Event) Effect {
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
                self.reset(allocator);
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
                self.phase = self.begin(allocator);
                effect.follow = true;
            },
            .key => |key| {
                if (!self.opened) return effect;
                switch (key) {
                    .previous, .next => {
                        if (self.selected) |index| {
                            const last = self.rows.items.len - 1;
                            self.selected = if (key == .previous)
                                (if (index == 0 and self.next == null) last else index -| 1)
                            else if (index == last and self.next == null) 0 else @min(last, index + 1);
                            self.phase = self.nearEnd(last - self.selected.?);
                        }
                        effect.follow = true;
                    },
                    .enter => {
                        if (self.selected == null) self.phase = self.retry();
                        self.activation = self.selection();
                    },
                    .refresh => {
                        self.activation = .none;
                        self.phase = self.begin(allocator);
                        effect.follow = true;
                    },
                }
            },
            .choose => |choice| if (self.currentResults(choice.generation)) {
                for (self.rows.items, 0..) |row, index| {
                    if (std.meta.eql(row.target, choice.target)) {
                        self.selected = index;
                        self.activation = self.selection();
                        effect.follow = true;
                        break;
                    }
                }
            },
            .viewport => |shown| if (self.currentResults(shown.generation)) {
                self.phase = self.nearEnd(self.rows.items.len -| shown.end);
            },
            .answered => |answered| {
                if (answered.upgrading) return self.stepWithAllocator(allocator, .interrupted);
                if (!self.opened or answered.work.generation != self.generation) return effect;
                if (answered.answer != .restart and !self.inFlight()) return effect;
                if (answered.answer != .restart and self.rows_generation != self.generation) self.reset(allocator);
                switch (answered.answer) {
                    .restart => _ = self.stepWithAllocator(allocator, .interrupted),
                    .ready => |page| {
                        const before = self.rows.items.len;
                        if (self.add(allocator, page)) {
                            self.phase = .ready;
                            if (self.rows.items.len == before) self.phase = self.more();
                        } else |_| self.phase = .failed;
                    },
                    .building => {
                        self.phase = .building;
                        self.retry_at = answered.at_ms + 1000;
                    },
                    .unsupported => {
                        self.next = null;
                        self.phase = .unsupported;
                    },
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
            .take_target => |facts| if (facts.permitted() and self.activation == .ready) {
                effect.target = self.activation.ready;
                self.activation = .none;
            },
            .interrupted => if (self.opened) {
                if (self.activation == .ready) self.activation = .none;
                self.phase = self.begin(allocator);
            },
            .poll => |poll| {
                if (poll.upgrading) {
                    effect.cancel = poll.busy;
                    if (self.pending != null) _ = self.stepWithAllocator(allocator, .interrupted);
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
                if (self.deadline()) |at| if (poll.at_ms >= at) {
                    self.phase = self.retry();
                    self.retry_at = poll.at_ms + 1000;
                };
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
            if (self.selected) |index| return .{ .ready = self.rows.items[index].destination() };
        }
        return if (self.inFlight() or self.phase == .building) .waiting else .none;
    }

    fn inFlight(self: *const Search) bool {
        return self.phase == .loading or self.phase == .paging;
    }

    fn reset(self: *Search, allocator: std.mem.Allocator) void {
        self.rows_generation = self.generation;
        self.rows.clearAndFree(allocator);
        self.limited = false;
        self.selected = null;
        self.next = null;
        self.catching_up = false;
    }

    fn begin(self: *Search, allocator: std.mem.Allocator) Phase {
        self.generation +%= 1;
        self.next = null;
        self.pending = null;
        if (std.mem.trim(u8, self.query.slice(), " \t\r\n").len == 0) {
            self.reset(allocator);
            self.work = null;
            return .idle;
        }
        if (self.rows.items.len == 0) self.reset(allocator);
        self.work = .{ .generation = self.generation, .request = .{ .start = self.query } };
        return .loading;
    }

    fn currentResults(self: *const Search, generation: u64) bool {
        return self.opened and generation == self.generation and generation == self.rows_generation;
    }

    fn nearEnd(self: *Search, remaining: usize) Phase {
        return if (remaining <= 4) self.more() else self.phase;
    }

    fn more(self: *Search) Phase {
        if ((self.phase != .ready and self.phase != .failed) or self.work != null) return self.phase;
        const cursor = self.next orelse return self.phase;
        self.work = .{ .generation = self.generation, .request = .{ .next = cursor } };
        return .paging;
    }

    fn retry(self: *Search) Phase {
        if (self.phase != .failed and self.phase != .building) return self.phase;
        self.work = .{ .generation = self.generation, .request = if (self.next) |cursor| .{ .next = cursor } else .{ .start = self.query } };
        return .loading;
    }

    fn add(self: *Search, allocator: std.mem.Allocator, page: Page) error{OutOfMemory}!void {
        const needed = @min(session_limit, self.rows.items.len + page.rows.len);
        if (needed > self.rows.capacity) {
            try self.rows.ensureTotalCapacityPrecise(allocator, @min(session_limit, @max(needed, self.rows.capacity * 2)));
        }
        self.catching_up = page.catching_up;
        incoming: for (page.rows) |row| {
            for (self.rows.items) |*prior| {
                if (std.mem.eql(u8, &prior.target.session, &row.target.session)) continue :incoming;
            }
            if (self.rows.items.len == session_limit) {
                self.limited = true;
                break;
            }
            self.rows.appendAssumeCapacity(row);
        }
        self.limited = self.limited or (self.rows.items.len == session_limit and page.next != null);
        self.next = if (self.limited) null else page.next;
        if (self.selected == null and self.rows.items.len != 0) self.selected = 0;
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

const take_presented: Event = .{ .take_target = .{ .main = true, .pasting = false, .upgrading = false, .presented = true, .switching = false } };

test "overview search waits for an uncovered presentation or handoff, outside paste and upgrade, and consumes once" {
    const row: Row = .{ .target = .{ .session = "aaaaaa".*, .position = 17, .ordinal = 3 }, .kind = .call, .label = null, .snippet = try .from("needle"), .archived = false };
    for ([_]bool{ false, true }) |switching| {
        var search: Search = .{};
        defer search.deinit(std.testing.allocator);
        _ = search.step(.{ .open = true });
        _ = search.step(.{ .typed = .{ .text = "needle", .cursor = 6 } });
        const work = search.step(.take_work).work.?;
        _ = search.step(.{ .key = .enter });
        const page: Page = .{ .rows = &.{row}, .next = null, .catching_up = false };
        try std.testing.expect(search.step(.{ .answered = .{ .work = work, .answer = .{ .ready = page } } }).accepted);
        var activation_event = take_presented;
        activation_event.take_target.presented = false;
        try std.testing.expect(search.step(activation_event).target == null);
        activation_event.take_target.switching = switching;
        activation_event.take_target.presented = !switching;
        inline for (.{ "main", "pasting", "upgrading" }) |field| {
            var blocked = activation_event;
            @field(blocked.take_target, field) = !@field(activation_event.take_target, field);
            try std.testing.expect(search.step(blocked).target == null);
        }
        try std.testing.expectEqualDeep(row.destination(), search.step(activation_event).target.?);
        try std.testing.expect(search.step(activation_event).target == null);
        try std.testing.expect(search.step(.take_work).work == null);
    }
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
        defer search.deinit(std.testing.allocator);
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
        defer search.deinit(std.testing.allocator);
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
            _ = search.step(.{ .viewport = .{ .generation = shown.generation, .end = shown.rows.len } });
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
        defer search.deinit(std.testing.allocator);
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
    defer search.deinit(std.testing.allocator);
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

test "overview search keeps distinct sessions across pages and caps results" {
    var search: Search = .{};
    defer search.deinit(std.testing.allocator);
    _ = search.step(.{ .open = false });
    _ = search.step(typedAll("match"));
    var work = search.step(.take_work).work.?;
    var rows: [@import("session_search.zig").max_hits]Row = undefined;
    var first: Row = undefined;
    for (0..session_limit / rows.len) |page| {
        for (&rows, 0..) |*row, index| {
            const n = page * rows.len + index;
            row.* = .{ .target = .{ .session = std.fmt.bytesToHex([_]u8{ @intCast(n >> 8), @truncate(n), 0 }, .lower), .position = n + 1, .ordinal = 0 }, .label = null, .snippet = try Snippet.from("match"), .archived = false };
        }
        if (page == 0) first = rows[0];
        try std.testing.expect(search.step(.{ .answered = .{ .work = work, .answer = .{ .ready = .{ .rows = &rows, .next = try Cursor.from("next"), .catching_up = false } } } }).accepted);
        const shown = search.presentation().?;
        try std.testing.expectEqual((page + 1) * rows.len, shown.rows.len);
        try std.testing.expectEqual(first.target, shown.rows[shown.selected.?].target);
        _ = search.step(.{ .viewport = .{ .generation = shown.generation, .end = shown.rows.len } });
        if (page + 1 == session_limit / rows.len) break;
        work = search.step(.take_work).work.?;
        if (page == 3) {
            try std.testing.expect(search.step(.{ .answered = .{ .work = work, .answer = .{ .ready = .{ .rows = &.{first}, .next = try Cursor.from("next"), .catching_up = false } } } }).accepted);
            try std.testing.expectEqual((page + 1) * rows.len, search.presentation().?.rows.len);
            work = search.step(.take_work).work.?;
        }
    }
    try std.testing.expect(search.presentation().?.limited);
    try std.testing.expect(!search.presentation().?.more_below);
    try std.testing.expect(search.step(.take_work).work == null);
    for ([_]Action{ .next, .previous }) |direction| {
        for (1..session_limit) |step_index| {
            _ = search.step(.{ .key = direction });
            const shown = search.presentation().?;
            const position = if (direction == .next) step_index + 1 else session_limit - step_index;
            try std.testing.expectEqual(position, shown.rows[shown.selected.?].target.position);
        }
    }
    _ = search.step(.{ .key = .enter });
    try std.testing.expectEqual(first.destination(), search.step(take_presented).target.?);
    _ = search.step(.{ .key = .refresh });
    try std.testing.expect(search.presentation().?.limited);
    const refreshed = search.step(.take_work).work.?;
    try std.testing.expect(search.step(.{ .answered = .{ .work = refreshed, .answer = .{ .ready = .{ .rows = &.{first}, .next = null, .catching_up = false } } } }).accepted);
    try std.testing.expect(!search.presentation().?.limited);
    try std.testing.expectEqual(@as(usize, 1), search.presentation().?.rows.len);
}

test "overview search edits unicode and retries a failed continuation" {
    var search: Search = .{};
    defer search.deinit(std.testing.allocator);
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
    defer search.deinit(std.testing.allocator);
    _ = search.step(.{ .open = false });
    _ = search.step(typedAll("old"));
    try std.testing.expect(search.step(.{ .poll = .{ .busy = true, .upgrading = false, .at_ms = 0 } }).cancel);
    _ = search.step(.{ .typed = .{ .text = "new old", .cursor = 4 } });
    const next = search.step(.{ .poll = .{ .busy = false, .upgrading = false, .at_ms = 0 } }).work.?;
    try std.testing.expectEqualStrings("new old", next.request.start.slice());
}

test "overview search holds at a continued boundary and retries a failed page without losing the target" {
    var storage: [4]Row = undefined;
    var buffer = std.heap.FixedBufferAllocator.init(std.mem.asBytes(&storage));
    const allocator = buffer.allocator();
    var search: Search = .{};
    defer search.deinit(allocator);
    _ = search.stepWithAllocator(allocator, .{ .open = false });
    _ = search.stepWithAllocator(allocator, typedAll("match"));
    const work = search.stepWithAllocator(allocator, .take_work).work.?;
    const first: Row = .{ .target = .{ .session = "aaaaaa".*, .position = 1, .ordinal = 0 }, .label = null, .snippet = .{}, .archived = false };
    var second = first;
    second.target.session = "bbbbbb".*;
    _ = search.stepWithAllocator(allocator, .{ .answered = .{ .work = work, .answer = .{ .ready = .{ .rows = &.{ first, second }, .next = try Cursor.from("next"), .catching_up = false } } } });
    _ = search.stepWithAllocator(allocator, .{ .viewport = .{ .generation = work.generation - 1, .end = 2 } });
    try std.testing.expect(search.stepWithAllocator(allocator, .take_work).work == null);
    _ = search.stepWithAllocator(allocator, .{ .key = .next });
    const continuation = search.stepWithAllocator(allocator, .take_work).work.?;
    _ = search.stepWithAllocator(allocator, .{ .key = .next });
    try std.testing.expect(search.stepWithAllocator(allocator, .take_work).work == null);
    try std.testing.expectEqual(@as(?usize, 1), search.presentation().?.selected);
    var third = first;
    third.target.session = "cccccc".*;
    const answer: Answer = .{ .ready = .{ .rows = &.{third}, .next = null, .catching_up = false } };
    const held = try allocator.alloc(Row, 2);
    _ = search.stepWithAllocator(allocator, .{ .answered = .{ .work = continuation, .answer = answer } });
    try std.testing.expectEqual(Status.failed, search.presentation().?.status);
    try std.testing.expect(search.presentation().?.more_below);
    allocator.free(held);
    _ = search.stepWithAllocator(allocator, .{ .viewport = .{ .generation = work.generation, .end = 2 } });
    const retry = search.stepWithAllocator(allocator, .take_work).work.?;
    try std.testing.expectEqualStrings("next", retry.request.next.slice());
    _ = search.stepWithAllocator(allocator, .{ .answered = .{ .work = retry, .answer = answer } });
    try std.testing.expect(!search.presentation().?.more_below);
    try std.testing.expectEqual(@as(usize, 3), search.presentation().?.rows.len);
    _ = search.stepWithAllocator(allocator, .{ .key = .enter });
    try std.testing.expectEqual(second.destination(), search.stepWithAllocator(allocator, take_presented).target.?);
    _ = search.stepWithAllocator(allocator, .close);
    _ = search.stepWithAllocator(allocator, .{ .open = false });
    try std.testing.expectEqual(@as(usize, 0), search.presentation().?.rows.len);
}

test "search Enter waits for the first match of this query only, even across empty pages" {
    const old: Row = .{ .target = .{ .session = "aaaaaa".*, .position = 1, .ordinal = 0 }, .label = null, .snippet = try Snippet.from("red"), .archived = false };
    const fresh: Row = .{ .target = .{ .session = "bbbbbb".*, .position = 2, .ordinal = 1 }, .label = null, .snippet = try Snippet.from("red kite"), .archived = false };
    const Outcome = enum { match, empty, more, edit, close, refresh, failed, unsupported, restart, building, superseded };
    for ([_]bool{ false, true }) |retained| for (std.enums.values(Outcome)) |outcome| {
        var search: Search = .{};
        defer search.deinit(std.testing.allocator);
        _ = search.step(.{ .open = false });
        if (retained) {
            _ = search.step(typedAll("red"));
            const first = search.step(.take_work).work.?;
            _ = search.step(.{ .answered = .{ .work = first, .answer = .{ .ready = .{ .rows = &.{old}, .next = null, .catching_up = false } } } });
        }
        _ = search.step(typedAll("red k"));
        var work = search.step(.take_work).work.?;
        _ = search.step(.{ .key = .enter });
        try std.testing.expect(search.step(take_presented).target == null);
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
                try std.testing.expect(search.step(take_presented).target == null);
                switch (outcome) {
                    .empty, .unsupported => _ = search.step(.{ .answered = .{ .work = work, .answer = .restart } }),
                    .failed, .building => _ = search.step(.retry),
                    else => {},
                }
                work = search.step(.take_work).work.?;
            },
        }
        _ = search.step(.{ .answered = .{ .work = work, .answer = .{ .ready = .{ .rows = &.{fresh}, .next = null, .catching_up = false } } } });
        const target = search.step(take_presented).target;
        switch (outcome) {
            .match, .more, .restart, .building => try std.testing.expectEqualDeep(@as(?Destination, .{ .match = fresh.target }), target),
            else => try std.testing.expect(target == null),
        }
        try std.testing.expect(search.step(take_presented).target == null);
    };
}

test "a click drawn during refinement cannot open a retained row even if it also matches the new query" {
    var search: Search = .{};
    defer search.deinit(std.testing.allocator);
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
    try std.testing.expect(search.step(take_presented).target == null);
    _ = search.step(.{ .answered = .{ .work = second, .answer = .{ .ready = page } } });
    _ = search.step(.{ .choose = drawn });
    try std.testing.expect(search.step(take_presented).target == null);
}

test "overview search rejects an obsolete drawn result rather than opening a newer witness" {
    var search: Search = .{};
    defer search.deinit(std.testing.allocator);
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
    try std.testing.expect(search.step(take_presented).target == null);
    _ = search.step(.{ .choose = .{ .generation = second.generation, .target = row.target } });
    try std.testing.expectEqual(row.destination(), search.step(take_presented).target.?);
}

test "overview search arrows only move the highlight; Enter or a click names the hit to open" {
    var rows: [3]Row = undefined;
    for (&rows, 0..) |*row, index| {
        row.* = .{ .target = .{ .session = std.fmt.bytesToHex([_]u8{ @intCast(index), 0, 0 }, .lower), .position = index + 1, .ordinal = 0 }, .label = null, .snippet = try Snippet.from("match"), .archived = false };
    }
    const Open = enum { none, enter, click };
    for ([_]Action{ .previous, .next }) |direction| for (1..5) |moves| for (std.enums.values(Open)) |open| {
        var search: Search = .{};
        defer search.deinit(std.testing.allocator);
        _ = search.step(.{ .open = false });
        _ = search.step(typedAll("match"));
        const work = search.step(.take_work).work.?;
        _ = search.step(.{ .answered = .{ .work = work, .answer = .{ .ready = .{ .rows = &rows, .next = null, .catching_up = false } } } });
        for (0..moves) |_| _ = search.step(.{ .key = direction });
        try std.testing.expect(search.step(take_presented).target == null);
        const at = search.presentation().?.selected.?;
        switch (open) {
            .none => try std.testing.expect(search.step(take_presented).target == null),
            .enter => {
                _ = search.step(.{ .key = .enter });
                try std.testing.expectEqual(rows[at].destination(), search.step(take_presented).target.?);
            },
            .click => {
                _ = search.step(.{ .choose = .{ .generation = work.generation, .target = rows[0].target } });
                try std.testing.expectEqual(rows[0].destination(), search.step(take_presented).target.?);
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
