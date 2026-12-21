const std = @import("std");
const reading = @import("session_reading.zig");
const activity = @import("activity_read.zig");
const feed = @import("widgets/Feed.zig");
const ReadPhase = @import("session_departure.zig").ReadPhase;

pub const scanDue = reading.scanDue;
pub const scan_interval_ns = reading.scan_interval_ns;

pub const Presentation = enum { waiting, ready, unavailable };

pub const Prefetch = enum { allow_margin, defer_margin };

pub const Pacing = enum { own, linked, owed };

pub const Unseen = struct {
    count: usize = 0,

    pub const Event = union(enum) { scanned: struct { rows: usize, following: bool }, viewed: struct { following: bool }, jumped };

    pub fn update(self: *Unseen, event: Event) void {
        switch (event) {
            .scanned => |scanned| if (!scanned.following) {
                self.count += scanned.rows;
            },
            .viewed => |viewed| if (viewed.following) {
                self.count = 0;
            },
            .jumped => self.count = 0,
        }
    }

    pub fn rows(self: *const Unseen) usize {
        return self.count;
    }
};

pub const Read = enum {
    opening,
    scan,
    fill_above,
    fill_below,
    permission,
    hint,

    pub fn phase(self: Read) ReadPhase {
        return switch (self) {
            .opening, .scan => .activity,
            .fill_above, .fill_below => .fill,
            .permission => .permission,
            .hint => .hint,
        };
    }
};

test "a feed read runs as a fill only when it fills an edge, and as its own phase for permission and hint" {
    const Case = struct { read: Read, phase: ReadPhase };
    const cases = [_]Case{
        .{ .read = .opening, .phase = .activity },
        .{ .read = .scan, .phase = .activity },
        .{ .read = .fill_above, .phase = .fill },
        .{ .read = .fill_below, .phase = .fill },
        .{ .read = .permission, .phase = .permission },
        .{ .read = .hint, .phase = .hint },
    };
    try std.testing.expectEqual(std.enums.values(Read).len, cases.len);
    for (cases) |case| try std.testing.expectEqual(case.phase, case.read.phase());
}

pub fn Policy(comptime Cursor: type) type {
    return struct {
        pub const Opening = struct {
            epoch: u64 = 0,
            phase: union(enum) { ready, requested, jumping, seeking: Edges, unavailable: ?Edges } = .requested,

            const Edges = struct { before: Cursor, end: Cursor };

            pub fn presentation(self: *const Opening) Presentation {
                return switch (self.phase) {
                    .ready => .ready,
                    .requested, .jumping, .seeking => .waiting,
                    .unavailable => .unavailable,
                };
            }

            pub fn before(self: *const Opening) ?Cursor {
                return if (self.phase == .seeking) self.phase.seeking.before else null;
            }

            pub fn current(self: *const Opening, read: Read, page: Page) bool {
                if (read == .opening) return page.opening_epoch == self.epoch;
                if (!page.opening_fill) return true;
                return self.phase == .seeking and page.opening_epoch == self.epoch and std.meta.eql(page.started_from, self.before());
            }

            pub fn accepts(self: *const Opening, phase: ReadPhase, read: Read, page: ?Page, same_message: bool) bool {
                if (phase != .activity and phase != .fill) return true;
                const requested_page = page orelse return true;
                return same_message and self.current(read, requested_page);
            }

            pub const Result = union(enum) { ordinary, waiting, replace: Cursor, stale, unavailable };

            pub fn receive(self: *Opening, read: Read, page: Page, empty: bool, at_start: bool, low: ?Cursor, high: ?Cursor) Result {
                if (!self.current(read, page)) return .stale;
                if (read != .opening and !page.opening_fill) return .ordinary;
                const end: ?Cursor = if (page.opening_fill) self.phase.seeking.end else high;
                if (empty and !at_start) {
                    const edge = low orelse return self.fail();
                    if (page.opening_fill) {
                        const previous = self.phase.seeking.before;
                        const direction = if (@typeInfo(Cursor) == .int) std.math.order(edge, previous) else edge.order(previous);
                        if (direction != .lt) return self.fail();
                    }
                    self.on(.{ .seek = .{ .before = edge, .end = end orelse return self.fail() } });
                    return .waiting;
                }
                self.on(.settled);
                return if (page.opening_fill) .{ .replace = end.? } else .ordinary;
            }

            fn fail(self: *Opening) Result {
                self.on(.failed);
                return .unavailable;
            }

            pub fn failed(self: *Opening, page: Page) void {
                if (page.opening_fill and self.current(.fill_above, page)) _ = self.fail();
            }

            pub fn retry(self: *Opening) bool {
                if (self.phase != .unavailable) return false;
                self.on(.retry_failed);
                return true;
            }

            pub fn scrolled(self: *Opening, has_rows: bool) void {
                if (self.retry() or !has_rows) return;
                if (self.phase == .jumping or self.phase == .seeking) self.on(.draft);
            }

            pub const Event = union(enum) {
                draft,
                accepted_message,
                created,
                landed: Read,
                seek: Edges,
                settled,
                failed,
                retry_failed,
                jump,
            };

            pub fn on(self: *Opening, event: Event) void {
                switch (event) {
                    .seek => |edges| self.phase = .{ .seeking = edges },
                    .settled => self.phase = .ready,
                    .failed => {
                        const failed_edges: ?Edges = if (self.phase == .seeking) self.phase.seeking else null;
                        self.phase = .{ .unavailable = failed_edges };
                    },
                    .retry_failed => {
                        self.epoch +%= 1;
                        const failed_edges = self.phase.unavailable;
                        self.phase = if (failed_edges) |edges| .{ .seeking = edges } else .requested;
                    },
                    .jump => {
                        self.epoch +%= 1;
                        self.phase = .jumping;
                    },
                    .draft, .created, .accepted_message => {
                        self.epoch +%= 1;
                        self.phase = if (event == .draft) .ready else .requested;
                    },
                    .landed => |read| {
                        if (read == .opening and (self.phase == .requested or self.phase == .jumping)) self.phase = .ready;
                        if (read == .scan and self.phase == .unavailable) self.phase = .{ .unavailable = null };
                    },
                }
            }

            pub fn landed(self: *Opening, read: Read, cycle: Cycle) void {
                if (read == .scan and self.phase == .seeking and !forwardAttaches(cycle.cursor, self.phase.seeking.end)) {
                    self.on(.jump);
                    return;
                }
                self.on(.{ .landed = read });
            }

            pub fn jumpToEnd(self: *Opening, at_end: bool) Jump {
                if (self.retry() or self.phase == .seeking) return .keep_frame;
                if (!at_end and self.phase == .ready) self.on(.jump);
                return if (at_end) .follow else .keep_frame;
            }

            pub fn owing(self: *const Opening) bool {
                return self.presentation() == .waiting;
            }

            pub fn feedRead(self: *const Opening, activity_page: bool) Read {
                return if (self.owing() and activity_page) .opening else .scan;
            }
        };

        pub const State = struct {
            opening: Presentation,
            opening_before: ?Cursor = null,
            opening_epoch: u64 = 0,
            now_ns: i96,
            scan_due_ns: i96,
            need: feed.Feed(Cursor).Need = .none,
            geometry_ready: bool = true,
            hint_due: bool = false,
            at_end: bool,
            low: ?Cursor = null,
            high: ?Cursor = null,
            scan: Cycle = .{},
            high_continues: bool = false,
            low_continued: bool = false,
            selection_held: bool = false,
            action_named: bool = false,
            choice_open: bool = false,
            submission: bool = false,
            fills: Fills = .{},

            pub fn demand(self: State) ?Demand {
                const side = switch (self.need) {
                    .none => return null,
                    .viewport, .margin => |side| side,
                };
                return switch (side) {
                    .above => .{ .above = self.low },
                    .below => if (!self.at_end) .{ .below = self.high } else null,
                };
            }
        };

        pub const Demand = union(enum) { above: ?Cursor, below: ?Cursor };

        pub const Fills = struct {
            blocked: ?Demand = null,

            pub fn failed(self: Fills, read: Read, page: Page) Fills {
                if (page.opening_fill) return self;
                return .{ .blocked = switch (read) {
                    .fill_above => .{ .above = page.started_from },
                    .fill_below => .{ .below = page.started_from },
                    else => return self,
                } };
            }

            pub fn observe(self: Fills, state: State) Fills {
                return if (state.opening == .waiting or !std.meta.eql(self.blocked, state.demand())) .{} else self;
            }

            pub fn scrolled(self: Fills, state: State, down: bool) Fills {
                const current = self.observe(state);
                const blocked = current.blocked orelse return current;
                const toward = switch (blocked) {
                    .above => !down,
                    .below => down,
                };
                return if (toward) .{} else current;
            }

            pub fn allows(self: Fills, state: State) bool {
                return self.blocked == null or !std.meta.eql(self.blocked, state.demand());
            }
        };

        pub fn nextRead(state: State, prefetch: Prefetch) ?Read {
            if (state.opening == .waiting and state.opening_before == null) return .opening;
            if (state.opening != .waiting and state.now_ns >= state.scan_due_ns) return .scan;
            if (state.action_named and !state.choice_open and !state.submission) return .permission;
            if (state.opening == .waiting) return .fill_above;
            if (!state.geometry_ready) return null;
            const demand = if (state.selection_held or !state.fills.allows(state)) null else state.demand();
            if (state.need == .viewport) if (demand) |side| return switch (side) {
                .above => .fill_above,
                .below => .fill_below,
            };
            if (state.hint_due) return .hint;
            if (prefetch == .defer_margin) return null;
            return if (demand) |side| switch (side) {
                .above => .fill_above,
                .below => .fill_below,
            } else null;
        }

        pub const Page = struct {
            direction: enum { backward, forward },
            kinds: enum { all, visible },
            view: activity.ActivityPage.View = .grouped,
            limit: u8 = activity.ActivityPage.items,
            started_from: ?Cursor,
            from: ?Cursor,
            novelty_after: ?Cursor = null,
            continuing: bool = false,
            piece: bool = false,
            opening_fill: bool = false,
            opening_epoch: u64 = 0,
        };

        pub const Cycle = struct {
            cursor: ?Cursor = null,
            catchup: ?struct { end: u64, novelty_after: ?Cursor } = null,

            pub fn page(self: Cycle) Page {
                return .{
                    .direction = .forward,
                    .kinds = .all,
                    .started_from = self.cursor,
                    .from = self.cursor,
                    .novelty_after = if (self.catchup) |sweep| sweep.novelty_after else self.cursor,
                    .continuing = self.catchup != null,
                };
            }

            pub fn landed(self: Cycle, asked: Page, cursor: ?Cursor, end: ?u64) Cycle {
                if (asked.kinds != .all) return self;
                return .{ .cursor = cursor, .catchup = if (end) |frozen| .{ .end = frozen, .novelty_after = asked.novelty_after } else null };
            }
        };

        pub const Pace = struct {
            cycle: Cycle = .{},
            next_ns: i96 = 0,

            pub const Event = union(enum) {
                poll_now,
                hold,
                landed: struct {
                    asked: Page,
                    position: u64,
                    ordinal: ?u64,
                    end: ?u64,
                    now_ns: i96,
                    status_owed: bool,
                    tools_shown: bool,
                    tools_received: bool,
                },
            };

            pub fn update(self: *Pace, event: Event) void {
                switch (event) {
                    .poll_now => self.next_ns = 0,
                    .hold => self.next_ns = std.math.maxInt(i96),
                    .landed => |landed| {
                        self.cycle = self.cycle.landed(landed.asked, edgeAt(landed.position, landed.ordinal), landed.end);
                        const tools_owed = landed.tools_shown and !landed.tools_received;
                        self.next_ns = scanDue(landed.now_ns, landed.status_owed or tools_owed);
                    },
                }
            }

            pub fn due(self: Pace, pacing: Pacing, tools_shown: bool) i96 {
                if (self.cycle.catchup != null) return self.next_ns;
                return switch (pacing) {
                    .owed => 0,
                    .linked => if (tools_shown or self.next_ns == 0) self.next_ns else std.math.maxInt(i96),
                    .own => self.next_ns,
                };
            }

            pub fn scanCycle(self: Pace) Cycle {
                return self.cycle;
            }

            pub fn sweeping(self: Pace) bool {
                return self.cycle.catchup != null;
            }

            pub fn at(self: Pace) At {
                const cursor = self.cycle.cursor;
                return .{
                    .position = if (cursor) |landed| landed.position else 0,
                    .ordinal = if (cursor) |landed| if (landed.ordinal == std.math.maxInt(u64)) null else landed.ordinal else null,
                    .end = if (self.cycle.catchup) |sweep| sweep.end else null,
                };
            }
        };

        pub const At = struct { position: u64, ordinal: ?u64, end: ?u64 };

        pub fn edgeAt(position: u64, ordinal: ?u64) ?Cursor {
            if (position == 0) return null;
            return .{ .position = position, .ordinal = ordinal orelse std.math.maxInt(u64) };
        }

        pub fn resumed(at: At, opening: bool) Page {
            const edge = edgeAt(at.position, at.ordinal);
            if (opening) return .{ .direction = .backward, .kinds = .all, .started_from = edge, .from = null };
            return .{ .direction = .forward, .kinds = .all, .started_from = edge, .from = edge, .novelty_after = edge, .continuing = at.end != null };
        }

        pub fn isNew(page: Page, key: Cursor) bool {
            return page.novelty_after == null or key.order(page.novelty_after.?) == .gt;
        }

        pub fn request(read: Read, state: State) ?Page {
            return switch (read) {
                .opening => .{ .direction = .backward, .kinds = .all, .started_from = null, .from = null, .opening_epoch = state.opening_epoch },
                .fill_above => if (state.opening_before) |edge| .{ .direction = .backward, .kinds = .visible, .started_from = edge, .from = edge, .opening_fill = true, .opening_epoch = state.opening_epoch } else .{ .direction = .backward, .kinds = .visible, .started_from = state.low, .from = state.low, .piece = state.low_continued },
                .scan => state.scan.page(),
                .fill_below => .{ .direction = .forward, .kinds = .visible, .started_from = state.high, .from = state.high, .novelty_after = state.high, .piece = state.high_continues },
                .permission, .hint => null,
            };
        }

        pub fn forwardAttaches(started_from: ?Cursor, window_high: ?Cursor) bool {
            return std.meta.eql(started_from, window_high);
        }

        pub fn applies(read: Read, started_from: ?Cursor, edge_now: ?Cursor) bool {
            return switch (read) {
                .fill_above => std.meta.eql(started_from, edge_now),
                .fill_below => forwardAttaches(started_from, edge_now),
                .opening, .scan, .permission, .hint => true,
            };
        }

        pub const Scan = struct {
            rows: union(enum) { append, count_only: usize },
        };

        pub fn applyScan(window_high: ?Cursor, scan_start: ?Cursor, rows: usize) Scan {
            return .{ .rows = if (forwardAttaches(scan_start, window_high)) .append else .{ .count_only = rows } };
        }

        pub const Window = struct { low: ?Cursor, high: ?Cursor, high_continues: bool = false };

        pub const Stage = struct {
            start: union(enum) { append, opening, reveal: Reveal },
            backward: bool,

            pub const Reveal = struct {
                key: Cursor,
                target: usize,
                first_page: bool,
            };

            pub fn revealed(self: Stage) ?Cursor {
                return if (self.start == .reveal) self.start.reveal.key else null;
            }

            pub fn row(self: Stage, step: usize, len: usize) struct { index: usize, prepend: bool } {
                if (self.start == .reveal) {
                    const target = self.start.reveal.target;
                    if (step == 0) return .{ .index = target, .prepend = false };
                    if (step <= target) return .{ .index = target - step, .prepend = true };
                    return .{ .index = step, .prepend = false };
                }
                return if (self.backward) .{ .index = len - step - 1, .prepend = true } else .{ .index = step, .prepend = false };
            }
        };

        pub const Landing = union(enum) {
            stale,
            count_only,
            stage: Stage,
        };

        pub fn land(read: Read, page: Page, reveal: ?Cursor, window: Window, rows: anytype) error{ActivityTargetMissing}!Landing {
            const edge = if (read == .fill_above) window.low else window.high;
            if (reveal == null and !applies(read, page.started_from, edge)) return .stale;
            if (read == .scan and (window.high_continues or applyScan(window.high, page.started_from, 0).rows == .count_only)) return .count_only;
            const backward = page.direction == .backward;
            if (reveal) |key| {
                for (rows, 0..) |each, index| if (each.key.order(key) == .eq)
                    return .{ .stage = .{ .start = .{ .reveal = .{ .key = key, .target = index, .first_page = page.started_from == null } }, .backward = backward } };
                return error.ActivityTargetMissing;
            }
            return .{ .stage = .{
                .start = if (read == .opening) .opening else .append,
                .backward = backward,
            } };
        }
    };
}

pub const Jump = enum { follow, keep_frame };

pub const CurrentTake = struct {
    line: bool,
    tools: bool,
    status: Status,

    pub const Status = enum { take, open, watch };
    pub const Asked = struct { line_stale: bool, open_status: bool, watch_status: bool, read_tools: bool };

    pub fn of(asked: Asked) ?CurrentTake {
        if (!(asked.line_stale or asked.open_status or asked.watch_status or asked.read_tools)) return null;
        return .{
            .line = asked.line_stale or asked.open_status,
            .tools = asked.line_stale or asked.read_tools,
            .status = if (asked.open_status) .open else if (asked.watch_status) .watch else .take,
        };
    }
};

test "a whole-chat page reads Current for a stale line, the status page or the tool list, and takes only what each needs" {
    const Case = struct { asked: CurrentTake.Asked, take: ?CurrentTake };
    const cases = [_]Case{
        .{ .asked = .{ .line_stale = false, .open_status = false, .watch_status = false, .read_tools = false }, .take = null },
        .{ .asked = .{ .line_stale = true, .open_status = false, .watch_status = false, .read_tools = false }, .take = .{ .line = true, .tools = true, .status = .take } },
        .{ .asked = .{ .line_stale = false, .open_status = true, .watch_status = false, .read_tools = false }, .take = .{ .line = true, .tools = false, .status = .open } },
        .{ .asked = .{ .line_stale = false, .open_status = false, .watch_status = true, .read_tools = false }, .take = .{ .line = false, .tools = false, .status = .watch } },
        .{ .asked = .{ .line_stale = false, .open_status = false, .watch_status = false, .read_tools = true }, .take = .{ .line = false, .tools = true, .status = .take } },
        .{ .asked = .{ .line_stale = false, .open_status = true, .watch_status = true, .read_tools = false }, .take = .{ .line = true, .tools = false, .status = .open } },
        .{ .asked = .{ .line_stale = false, .open_status = false, .watch_status = true, .read_tools = true }, .take = .{ .line = false, .tools = true, .status = .watch } },
        .{ .asked = .{ .line_stale = true, .open_status = false, .watch_status = true, .read_tools = true }, .take = .{ .line = true, .tools = true, .status = .watch } },
        .{ .asked = .{ .line_stale = true, .open_status = true, .watch_status = true, .read_tools = true }, .take = .{ .line = true, .tools = true, .status = .open } },
    };
    for (cases) |case| try std.testing.expectEqual(case.take, CurrentTake.of(case.asked));
}

test "feed_reads owes an opening read from acceptance, creation and a jump away from the end until one lands" {
    const Opening = Policy(u64).Opening;
    for ([_]bool{ false, true }) |owed| {
        const cases = [_]struct { event: Opening.Event, after: bool }{
            .{ .event = .draft, .after = false },
            .{ .event = .accepted_message, .after = true },
            .{ .event = .created, .after = true },
        };
        for (cases) |case| {
            var opening: Opening = .{ .phase = if (owed) .requested else .ready };
            opening.on(case.event);
            try std.testing.expectEqual(case.after, opening.owing());
        }
        for (std.enums.values(Read)) |read| {
            var opening: Opening = .{ .phase = if (owed) .requested else .ready };
            opening.on(.{ .landed = read });
            try std.testing.expectEqual(owed and read != .opening, opening.owing());
        }
        for ([_]bool{ false, true }) |at_end| {
            var opening: Opening = .{ .phase = if (owed) .requested else .ready };
            try std.testing.expectEqual(@as(Jump, if (at_end) .follow else .keep_frame), opening.jumpToEnd(at_end));
            try std.testing.expectEqual(owed or !at_end, opening.owing());
        }
    }
}

test "feed_reads takes the owed opening read only on an activity page" {
    const Opening = Policy(u64).Opening;
    const cases = [_]struct { owed: bool, activity: bool, read: Read }{
        .{ .owed = false, .activity = false, .read = .scan },
        .{ .owed = false, .activity = true, .read = .scan },
        .{ .owed = true, .activity = false, .read = .scan },
        .{ .owed = true, .activity = true, .read = .opening },
    };
    for (cases) |case| {
        const opening: Opening = .{ .phase = if (case.owed) .requested else .ready };
        try std.testing.expectEqual(case.read, opening.feedRead(case.activity));
        try std.testing.expectEqual(case.owed, opening.owing());
    }
}

test "feed_reads policy: opening, fair fills, stale edges, live scan and jump" {
    const Key = struct {
        position: u64,
        ordinal: u64 = 0,
        pub fn order(a: @This(), b: @This()) std.math.Order {
            const primary = std.math.order(a.position, b.position);
            return if (primary == .eq) std.math.order(a.ordinal, b.ordinal) else primary;
        }
    };
    const P = Policy(Key);
    const F = feed.Feed(Key);
    const low: Key = .{ .position = 10 };
    const high: Key = .{ .position = 30, .ordinal = 2 };
    var state: P.State = .{ .opening = .waiting, .now_ns = 0, .scan_due_ns = 0, .at_end = true, .action_named = true };

    for ([_]F.Need{ .none, .{ .viewport = .above }, .{ .viewport = .below }, .{ .margin = .above }, .{ .margin = .below } }) |need| {
        state.need = need;
        try std.testing.expectEqual(Read.opening, P.nextRead(state, .allow_margin).?);
    }
    state.low = low;
    state.high = high;
    state.scan.cursor = .{ .position = 40 };
    const opening = P.request(.opening, state).?;
    try std.testing.expect(opening.direction == .backward and opening.kinds == .all);
    try std.testing.expect(opening.from == null);
    try std.testing.expectEqual(@as(u8, 16), opening.limit);

    state.opening = .ready;
    state.scan_due_ns = scanDue(0, false);
    var view: F = .{};
    const entries: []const F.Entry = &.{.{ .key = high, .lines = &.{2} }};
    state.need = view.need(entries, 10, .{ .start = false, .end = true });
    try std.testing.expectEqual(Read.permission, P.nextRead(state, .allow_margin).?);
    state.action_named = false;
    try std.testing.expectEqual(Read.fill_above, P.nextRead(state, .allow_margin).?);
    const above = P.request(.fill_above, state).?;
    try std.testing.expect(above.direction == .backward and above.kinds == .visible);
    try std.testing.expect(std.meta.eql(@as(?Key, low), above.from));
    state.need = view.need(entries, 10, .{ .start = true, .end = true });
    state.action_named = true;
    try std.testing.expectEqual(Read.permission, P.nextRead(state, .allow_margin).?);
    state.action_named = false;
    try std.testing.expectEqual(@as(?Read, null), P.nextRead(state, .allow_margin));

    state.need = .{ .margin = .above };
    var scans: usize = 0;
    for (0..20) |i| {
        state.now_ns = @as(i96, @intCast(i)) * 50_000_000;
        const expected: Read = if (i == 5 or i == 10 or i == 15) .scan else .fill_above;
        try std.testing.expectEqual(expected, P.nextRead(state, .allow_margin).?);
        if (expected == .scan) {
            scans += 1;
            state.scan_due_ns = scanDue(state.now_ns, false);
        }
    }
    try std.testing.expectEqual(@as(usize, 3), scans);
    state.now_ns = 0;
    state.need = .{ .margin = .below };
    try std.testing.expectEqual(@as(?Read, null), P.nextRead(state, .allow_margin));
    state.at_end = false;
    try std.testing.expectEqual(Read.fill_below, P.nextRead(state, .allow_margin).?);
    state.now_ns = state.scan_due_ns;
    try std.testing.expectEqual(Read.scan, P.nextRead(state, .allow_margin).?);

    for ([_]Read{ .fill_above, .fill_below }) |read| {
        try std.testing.expect(P.applies(read, high, high));
        const changed = [_]?Key{ low, null, .{ .position = 30, .ordinal = 3 } };
        for (changed) |edge| try std.testing.expect(!P.applies(read, high, edge));
        try std.testing.expect(P.applies(read, null, null));
        try std.testing.expect(!P.applies(read, null, high));
    }
    for ([_]Read{ .scan, .opening, .permission }) |read| try std.testing.expect(P.applies(read, high, low));
    for ([_]usize{ 0, 7 }) |rows| {
        const attached = P.applyScan(high, high, rows);
        try std.testing.expect(attached.rows == .append);
        const detached = P.applyScan(low, high, rows);
        try std.testing.expectEqual(rows, detached.rows.count_only);
        const ordinal_changed = P.applyScan(.{ .position = 30, .ordinal = 1 }, high, rows);
        try std.testing.expectEqual(rows, ordinal_changed.rows.count_only);
    }
    try std.testing.expect(P.applyScan(null, null, 0).rows == .append);
    try std.testing.expectEqual(@as(usize, 7), P.applyScan(null, high, 7).rows.count_only);
    var jumped: P.Opening = .{ .phase = .ready };
    _ = jumped.jumpToEnd(false);
    state.opening = jumped.presentation();
    try std.testing.expectEqual(Read.opening, P.nextRead(state, .allow_margin).?);

    const independent_scan = P.request(.scan, state).?;
    try std.testing.expect(std.meta.eql(state.scan.cursor, independent_scan.started_from));
    try std.testing.expect(std.meta.eql(state.scan.cursor, independent_scan.from));
    try std.testing.expectEqual(@as(usize, 2), P.applyScan(state.high, independent_scan.started_from, 2).rows.count_only);
    const independent_fill = P.request(.fill_below, state).?;
    try std.testing.expect(std.meta.eql(state.high, independent_fill.started_from));
    try std.testing.expect(std.meta.eql(state.high, independent_fill.from));

    for ([_]Read{ .scan, .fill_below }) |read| {
        state.scan.cursor = high;
        const page = P.request(read, state).?;
        try std.testing.expect(page.direction == .forward);
        try std.testing.expectEqual(read == .scan, page.kinds == .all);
        try std.testing.expect(std.meta.eql(@as(?Key, high), page.from));
        try std.testing.expect(std.meta.eql(@as(?Key, high), page.started_from));
        try std.testing.expect(P.applyScan(high, page.started_from, 2).rows == .append);
    }
    try std.testing.expect(P.request(.permission, state) == null);

    state = .{ .opening = .ready, .now_ns = 0, .scan_due_ns = 1, .at_end = true };
    for ([_]bool{ false, true }) |named| for ([_]bool{ false, true }) |choice| for ([_]bool{ false, true }) |submitted| {
        state.action_named = named;
        state.choice_open = choice;
        state.submission = submitted;
        try std.testing.expectEqual(named and !choice and !submitted, P.nextRead(state, .allow_margin) == .permission);
    };
    try std.testing.expectEqual(@as(i96, 250_000_000), scanDue(0, false));
    try std.testing.expectEqual(@as(i96, 0), scanDue(10, true));
}

test "feed_reads orders measured viewport and hint before margins without starving live work" {
    const P = Policy(u64);
    for ([_]@FieldType(P.State, "need"){ .none, .{ .viewport = .above }, .{ .viewport = .below }, .{ .margin = .above }, .{ .margin = .below } }) |need| {
        for ([_]bool{ false, true }) |geometry| for ([_]bool{ false, true }) |hint_due| for ([_]bool{ false, true }) |blocked| for ([_]bool{ false, true }) |selection| {
            var state: P.State = .{ .opening = .ready, .now_ns = 0, .scan_due_ns = 1, .at_end = false, .low = 10, .high = 20, .need = need, .geometry_ready = geometry, .hint_due = hint_due, .selection_held = selection };
            if (blocked) state.fills.blocked = state.demand();
            const fill: ?Read = if (state.demand()) |demand| switch (demand) {
                .above => .fill_above,
                .below => .fill_below,
            } else null;
            const actionable = geometry and !selection and !blocked and fill != null;
            const expected: ?Read = if (!geometry) null else if (need == .viewport and actionable) fill else if (hint_due) .hint else if (actionable) fill else null;
            try std.testing.expectEqual(expected, P.nextRead(state, .allow_margin));
            const viewport_only: ?Read = if (!geometry) null else if (need == .viewport and actionable) fill else if (hint_due) .hint else null;
            try std.testing.expectEqual(viewport_only, P.nextRead(state, .defer_margin));
            state.action_named = true;
            try std.testing.expectEqual(Read.permission, P.nextRead(state, .allow_margin).?);
            state.now_ns = 1;
            try std.testing.expectEqual(Read.scan, P.nextRead(state, .allow_margin).?);
            state.opening = .waiting;
            try std.testing.expectEqual(Read.opening, P.nextRead(state, .allow_margin).?);
        };
    }
}

test "feed_reads holds fills during selection without holding scans or permission" {
    const P = Policy(u64);
    for (std.enums.values(feed.Feed(u64).Side)) |side| {
        for ([_]@FieldType(P.State, "need"){ .{ .viewport = side }, .{ .margin = side } }) |need| {
            for (std.enums.values(Prefetch)) |prefetch| {
                for ([_]bool{ false, true }) |at_end| for ([_]bool{ false, true }) |held| {
                    var state: P.State = .{ .opening = .ready, .now_ns = 0, .scan_due_ns = 1, .need = need, .at_end = at_end, .selection_held = held };
                    const admitted = !held and !(side == .below and at_end) and (need == .viewport or prefetch == .allow_margin);
                    const fill: Read = if (side == .above) .fill_above else .fill_below;
                    try std.testing.expectEqual(if (admitted) @as(?Read, fill) else null, P.nextRead(state, prefetch));
                    state.action_named = true;
                    try std.testing.expectEqual(Read.permission, P.nextRead(state, prefetch).?);
                    state.now_ns = state.scan_due_ns;
                    try std.testing.expectEqual(Read.scan, P.nextRead(state, prefetch).?);
                    state.opening = .waiting;
                    try std.testing.expectEqual(Read.opening, P.nextRead(state, prefetch).?);
                };
            }
        }
    }
}

test "feed_reads scan cycle advances each page while keeping its original novelty boundary" {
    const Key = struct {
        position: u64,
        ordinal: u64 = 0,
        pub fn order(a: @This(), b: @This()) std.math.Order {
            const primary = std.math.order(a.position, b.position);
            return if (primary == .eq) std.math.order(a.ordinal, b.ordinal) else primary;
        }
    };
    const P = Policy(Key);
    for ([_]?Key{ null, .{ .position = 20, .ordinal = 2 } }) |origin| {
        var cycle: P.Cycle = .{ .cursor = origin };
        for ([_]u64{ 8, 16, 24 }, 0..) |position, index| {
            const page = cycle.page();
            try std.testing.expectEqualDeep(cycle.cursor, page.from);
            try std.testing.expectEqualDeep(origin, page.novelty_after);
            try std.testing.expectEqual(index != 0, page.continuing);
            for ([_]Key{ .{ .position = 20, .ordinal = 1 }, .{ .position = 20, .ordinal = 2 }, .{ .position = 20, .ordinal = 3 }, .{ .position = 21 } }) |key| {
                try std.testing.expectEqual(origin == null or key.order(origin.?) == .gt, P.isNew(page, key));
            }
            const unchanged = cycle.landed(.{ .direction = .backward, .kinds = .visible, .started_from = null, .from = null }, .{ .position = 99 }, null);
            try std.testing.expectEqualDeep(cycle, unchanged);
            cycle = cycle.landed(page, .{ .position = position }, if (index < 2) 24 else null);
        }
        try std.testing.expect(cycle.catchup == null);
        try std.testing.expectEqualDeep(@as(?Key, .{ .position = 24 }), cycle.page().novelty_after);
        cycle = cycle.landed(.{ .direction = .backward, .kinds = .all, .started_from = null, .from = null }, .{ .position = 40 }, null);
        try std.testing.expectEqualDeep(@as(?Key, .{ .position = 40 }), cycle.page().novelty_after);
    }
}

test "feed_reads paces the chat's scans: polled, held, landed, and who paces them" {
    const Key = struct { position: u64, ordinal: u64 = 0 };
    const P = Policy(Key);
    const max = std.math.maxInt(i96);
    const all: P.Page = .{ .direction = .forward, .kinds = .all, .started_from = null, .from = null };
    const visible: P.Page = .{ .direction = .backward, .kinds = .visible, .started_from = null, .from = null };
    const Landed = @FieldType(P.Pace.Event, "landed");
    const Case = struct {
        events: []const P.Pace.Event,
        next_ns: i96,
        due: struct { own: i96, linked: i96, owed: i96 },
        at: struct { position: u64, ordinal: ?u64, end: ?u64 } = .{ .position = 0, .ordinal = null, .end = null },
    };
    const landed = struct {
        fn at(page: P.Page, position: u64, ordinal: ?u64, end: ?u64, status_owed: bool) P.Pace.Event {
            return .{ .landed = Landed{ .asked = page, .position = position, .ordinal = ordinal, .end = end, .now_ns = 10, .status_owed = status_owed, .tools_shown = false, .tools_received = false } };
        }
    }.at;
    const cases = [_]Case{
        .{ .events = &.{}, .next_ns = 0, .due = .{ .own = 0, .linked = 0, .owed = 0 } },
        .{ .events = &.{.hold}, .next_ns = max, .due = .{ .own = max, .linked = max, .owed = 0 } },
        .{ .events = &.{ .hold, .poll_now }, .next_ns = 0, .due = .{ .own = 0, .linked = 0, .owed = 0 } },
        .{ .events = &.{landed(all, 7, 2, null, false)}, .next_ns = scanDue(10, false), .due = .{ .own = scanDue(10, false), .linked = max, .owed = 0 }, .at = .{ .position = 7, .ordinal = 2, .end = null } },
        .{ .events = &.{landed(all, 7, 2, null, true)}, .next_ns = scanDue(10, true), .due = .{ .own = scanDue(10, true), .linked = if (scanDue(10, true) == 0) 0 else max, .owed = 0 }, .at = .{ .position = 7, .ordinal = 2, .end = null } },
        .{ .events = &.{landed(all, 7, null, null, false)}, .next_ns = scanDue(10, false), .due = .{ .own = scanDue(10, false), .linked = max, .owed = 0 }, .at = .{ .position = 7, .ordinal = null, .end = null } },
        .{ .events = &.{landed(all, 0, 3, null, false)}, .next_ns = scanDue(10, false), .due = .{ .own = scanDue(10, false), .linked = max, .owed = 0 } },
        .{ .events = &.{landed(all, 7, 2, 20, false)}, .next_ns = scanDue(10, false), .due = .{ .own = scanDue(10, false), .linked = scanDue(10, false), .owed = scanDue(10, false) }, .at = .{ .position = 7, .ordinal = 2, .end = 20 } },
        .{ .events = &.{ landed(all, 7, 2, 20, false), landed(all, 9, 1, null, false) }, .next_ns = scanDue(10, false), .due = .{ .own = scanDue(10, false), .linked = max, .owed = 0 }, .at = .{ .position = 9, .ordinal = 1, .end = null } },
        .{ .events = &.{ landed(all, 7, 2, null, false), landed(visible, 40, 1, 50, false) }, .next_ns = scanDue(10, false), .due = .{ .own = scanDue(10, false), .linked = max, .owed = 0 }, .at = .{ .position = 7, .ordinal = 2, .end = null } },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var pace: P.Pace = .{};
        for (case.events) |event| pace.update(event);
        try std.testing.expectEqual(case.next_ns, pace.next_ns);
        for ([_]bool{ false, true }) |shown| {
            try std.testing.expectEqual(case.due.own, pace.due(.own, shown));
            try std.testing.expectEqual(if (shown) case.due.own else case.due.linked, pace.due(.linked, shown));
            try std.testing.expectEqual(case.due.owed, pace.due(.owed, shown));
        }
        try std.testing.expectEqual(case.at.end != null, pace.sweeping());
        const at = pace.at();
        try std.testing.expectEqual(case.at.position, at.position);
        try std.testing.expectEqual(case.at.ordinal, at.ordinal);
        try std.testing.expectEqual(case.at.end, at.end);
    }
}

test "feed_reads resumes a scan with no feed page from the job's cursor: opening reads back from nothing, a scan reads on from its edge" {
    const Key = struct { position: u64, ordinal: u64 = 0 };
    const P = Policy(Key);
    const max = std.math.maxInt(u64);
    const Case = struct { at: P.At, opening: bool, want: P.Page };
    const cases = [_]Case{
        .{ .at = .{ .position = 0, .ordinal = null, .end = null }, .opening = true, .want = .{ .direction = .backward, .kinds = .all, .started_from = null, .from = null } },
        .{ .at = .{ .position = 0, .ordinal = 3, .end = 20 }, .opening = true, .want = .{ .direction = .backward, .kinds = .all, .started_from = null, .from = null } },
        .{ .at = .{ .position = 7, .ordinal = 2, .end = 20 }, .opening = true, .want = .{ .direction = .backward, .kinds = .all, .started_from = .{ .position = 7, .ordinal = 2 }, .from = null } },
        .{ .at = .{ .position = 7, .ordinal = null, .end = null }, .opening = true, .want = .{ .direction = .backward, .kinds = .all, .started_from = .{ .position = 7, .ordinal = max }, .from = null } },
        .{ .at = .{ .position = 0, .ordinal = null, .end = null }, .opening = false, .want = .{ .direction = .forward, .kinds = .all, .started_from = null, .from = null } },
        .{ .at = .{ .position = 0, .ordinal = 3, .end = 20 }, .opening = false, .want = .{ .direction = .forward, .kinds = .all, .started_from = null, .from = null, .continuing = true } },
        .{ .at = .{ .position = 7, .ordinal = 2, .end = null }, .opening = false, .want = .{ .direction = .forward, .kinds = .all, .started_from = .{ .position = 7, .ordinal = 2 }, .from = .{ .position = 7, .ordinal = 2 }, .novelty_after = .{ .position = 7, .ordinal = 2 } } },
        .{ .at = .{ .position = 7, .ordinal = null, .end = 20 }, .opening = false, .want = .{ .direction = .forward, .kinds = .all, .started_from = .{ .position = 7, .ordinal = max }, .from = .{ .position = 7, .ordinal = max }, .novelty_after = .{ .position = 7, .ordinal = max }, .continuing = true } },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        try std.testing.expectEqual(case.want, P.resumed(case.at, case.opening));
    }
}

test "feed_reads failed fills wait for edge intent without starving live scans or approval" {
    const Key = struct { position: u64, ordinal: u64 = 0 };
    const P = Policy(Key);
    for ([_]Read{ .fill_above, .fill_below }) |read| {
        const down = read == .fill_below;
        var state: P.State = .{ .opening = .ready, .now_ns = 0, .scan_due_ns = 1, .at_end = false, .low = .{ .position = 10 }, .high = .{ .position = 30 }, .need = .{ .viewport = if (down) .below else .above } };
        const page = P.request(read, state).?;
        try std.testing.expectEqual(read, P.nextRead(state, .allow_margin).?);
        state.fills = state.fills.failed(read, page).observe(state);
        state.need = .{ .margin = if (down) .below else .above };
        state.fills = state.fills.observe(state);
        try std.testing.expect(P.nextRead(state, .allow_margin) == null);
        state.need = .{ .viewport = if (down) .below else .above };
        for (0..3) |_| {
            state.fills = state.fills.observe(state);
            try std.testing.expect(P.nextRead(state, .allow_margin) == null);
        }
        for ([_]bool{ true, true, false }) |held| {
            state.selection_held = held;
            try std.testing.expect(P.nextRead(state, .allow_margin) == null);
        }
        state.now_ns = 1;
        try std.testing.expectEqual(Read.scan, P.nextRead(state, .allow_margin).?);
        state.now_ns = 0;
        state.action_named = true;
        try std.testing.expectEqual(Read.permission, P.nextRead(state, .allow_margin).?);
        state.fills = state.fills.failed(.scan, page).failed(.permission, page).observe(state);
        state.action_named = false;
        try std.testing.expect(P.nextRead(state, .allow_margin) == null);
        state.fills = state.fills.scrolled(state, !down);
        try std.testing.expect(P.nextRead(state, .allow_margin) == null);
        state.fills = state.fills.scrolled(state, down);
        try std.testing.expectEqual(read, P.nextRead(state, .allow_margin).?);
        state.action_named = true;
        try std.testing.expectEqual(Read.permission, P.nextRead(state, .allow_margin).?);
        state.action_named = false;
        state.fills = state.fills.failed(read, page);
        state.need = .none;
        state.fills = state.fills.observe(state);
        state.need = .{ .viewport = if (down) .below else .above };
        try std.testing.expectEqual(read, P.nextRead(state, .allow_margin).?);
        if (down) state.high.?.ordinal = 1 else state.low.?.ordinal = 1;
        state.fills = state.fills.failed(read, page).observe(state);
        try std.testing.expectEqual(read, P.nextRead(state, .allow_margin).?);
        state.fills = state.fills.failed(read, P.request(read, state).?);
        state.opening = .waiting;
        state.fills = state.fills.observe(state);
        try std.testing.expect(state.fills.blocked == null);
        try std.testing.expectEqual(Read.opening, P.nextRead(state, .allow_margin).?);
    }
}

test "feed_reads lands a page: stale or counted pages stay out, and staging names its start, row order and direction" {
    const Key = struct {
        position: u64,
        pub fn order(a: @This(), b: @This()) std.math.Order {
            return std.math.order(a.position, b.position);
        }
    };
    const P = Policy(Key);
    const Row = struct { key: Key };
    const rows = [_]Row{ .{ .key = .{ .position = 10 } }, .{ .key = .{ .position = 20 } }, .{ .key = .{ .position = 30 } } };
    const window: P.Window = .{ .low = .{ .position = 5 }, .high = .{ .position = 8 } };
    const moved: P.Window = .{ .low = .{ .position = 4 }, .high = .{ .position = 9 } };
    const forward: P.Page = .{ .direction = .forward, .kinds = .all, .started_from = window.high, .from = window.high };
    const backward: P.Page = .{ .direction = .backward, .kinds = .visible, .started_from = window.low, .from = window.low };
    const opening: P.Page = .{ .direction = .backward, .kinds = .all, .started_from = null, .from = null };
    const middle: Key = .{ .position = 20 };

    try std.testing.expectEqual(P.Landing.stale, try P.land(.fill_below, forward, null, moved, &rows));
    try std.testing.expectEqual(P.Landing.stale, try P.land(.fill_above, backward, null, moved, &rows));
    try std.testing.expectEqual(P.Landing.count_only, try P.land(.scan, forward, null, moved, &rows));
    try std.testing.expectEqual(P.Landing.count_only, try P.land(.scan, forward, null, .{ .low = window.low, .high = window.high, .high_continues = true }, &rows));
    try std.testing.expect(try P.land(.scan, forward, null, window, rows[0..0]) == .stage);
    try std.testing.expectEqual(P.Landing.count_only, try P.land(.scan, forward, middle, moved, &rows));
    try std.testing.expect(try P.land(.fill_below, forward, middle, moved, &rows) == .stage);
    try std.testing.expect(try P.land(.fill_above, backward, middle, moved, &rows) == .stage);
    try std.testing.expectError(error.ActivityTargetMissing, P.land(.fill_below, forward, .{ .position = 25 }, window, &rows));

    const Start = @FieldType(P.Stage, "start");
    const Case = struct { Read, P.Page, ?Key, P.Window, Start, bool, [3]usize, [3]bool };
    for ([_]Case{
        .{ .fill_below, forward, null, window, .append, false, .{ 0, 1, 2 }, .{ false, false, false } },
        .{ .fill_above, backward, null, window, .append, true, .{ 2, 1, 0 }, .{ true, true, true } },
        .{ .opening, opening, null, window, .opening, true, .{ 2, 1, 0 }, .{ true, true, true } },
        .{ .scan, forward, null, window, .append, false, .{ 0, 1, 2 }, .{ false, false, false } },
        .{ .fill_below, forward, middle, window, .{ .reveal = .{ .key = middle, .target = 1, .first_page = false } }, false, .{ 1, 0, 2 }, .{ false, true, false } },
        .{ .fill_below, opening, .{ .position = 30 }, window, .{ .reveal = .{ .key = .{ .position = 30 }, .target = 2, .first_page = true } }, true, .{ 2, 1, 0 }, .{ false, true, true } },
        .{ .fill_above, backward, .{ .position = 10 }, window, .{ .reveal = .{ .key = .{ .position = 10 }, .target = 0, .first_page = false } }, true, .{ 0, 1, 2 }, .{ false, false, false } },
        .{ .opening, opening, middle, window, .{ .reveal = .{ .key = middle, .target = 1, .first_page = true } }, true, .{ 1, 0, 2 }, .{ false, true, false } },
    }, 0..) |case, index| {
        errdefer std.debug.print("landing case {d}\n", .{index});
        const stage = (try P.land(case[0], case[1], case[2], case[3], &rows)).stage;
        try std.testing.expectEqualDeep(case[4], stage.start);
        try std.testing.expectEqual(case[5], stage.backward);
        try std.testing.expectEqual(case[2], stage.revealed());
        for (0..rows.len) |step| {
            const at = stage.row(step, rows.len);
            try std.testing.expectEqual(case[6][step], at.index);
            try std.testing.expectEqual(case[7][step], at.prepend);
        }
    }
}

test "feed_reads counts new rows below only while the reader looks away, until it follows or jumps" {
    const Case = struct { events: []const Unseen.Event, rows: usize };
    const away: Unseen.Event = .{ .scanned = .{ .rows = 2, .following = false } };
    const cases = [_]Case{
        .{ .events = &.{}, .rows = 0 },
        .{ .events = &.{away}, .rows = 2 },
        .{ .events = &.{ away, away }, .rows = 4 },
        .{ .events = &.{.{ .scanned = .{ .rows = 2, .following = true } }}, .rows = 0 },
        .{ .events = &.{ away, .{ .viewed = .{ .following = false } } }, .rows = 2 },
        .{ .events = &.{ away, .{ .viewed = .{ .following = true } } }, .rows = 0 },
        .{ .events = &.{ away, .jumped }, .rows = 0 },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var unseen: Unseen = .{};
        for (case.events) |event| unseen.update(event);
        try std.testing.expectEqual(case.rows, unseen.rows());
    }
}

test "a sparse tail advances without geometry, rejects stale completions, and accepts authoritative emptiness" {
    const P = Policy(u64);
    var opening: P.Opening = .{};
    var state: P.State = .{ .opening = .waiting, .geometry_ready = false, .at_end = false, .now_ns = 1, .scan_due_ns = 0 };
    const first = P.request(.opening, state).?;
    try std.testing.expect(opening.receive(.opening, first, true, false, 33, 48) == .waiting);
    opening.on(.{ .landed = .opening });
    state.opening = opening.presentation();
    state.opening_before = opening.before();
    try std.testing.expectEqual(Read.fill_above, P.nextRead(state, .defer_margin).?);
    const fill = P.request(.fill_above, state).?;
    try std.testing.expectEqual(33, fill.from.?);
    try std.testing.expect(opening.receive(.fill_above, fill, true, false, 17, 32) == .waiting);
    try std.testing.expect(opening.receive(.fill_above, fill, false, false, 17, 32) == .stale);
    opening.failed(fill);
    try std.testing.expectEqual(17, opening.before().?);
    state.opening_before = opening.before();
    const finish = P.request(.fill_above, state).?;
    try std.testing.expectEqual(48, opening.receive(.fill_above, finish, true, true, null, null).replace);
    try std.testing.expect(!opening.owing());
    opening.on(.created);
    state.opening_epoch = opening.epoch;
    try std.testing.expect(opening.receive(.opening, P.request(.opening, state).?, true, true, null, null) == .ordinary);
    opening.on(.{ .landed = .opening });
    try std.testing.expect(!opening.owing());
}

test "a sparse tail stops on missing or nondecreasing edges and retries only the failed intent" {
    const P = Policy(u64);
    for ([_]?u64{ null, 33, 40 }) |stalled| {
        var opening: P.Opening = .{};
        var state: P.State = .{ .opening = .waiting, .geometry_ready = false, .at_end = false, .now_ns = 1, .scan_due_ns = 100 };
        try std.testing.expect(!opening.retry());
        const first = P.request(.opening, state).?;
        try std.testing.expect(opening.receive(.opening, first, true, false, 33, 48) == .waiting);
        opening.on(.{ .landed = .opening });
        state.opening_before = opening.before();
        const fill = P.request(.fill_above, state).?;
        try std.testing.expect(opening.receive(.fill_above, fill, true, false, stalled, 40) == .unavailable);
        try std.testing.expectEqual(.unavailable, opening.presentation());
        state.opening = opening.presentation();
        state.opening_before = opening.before();
        try std.testing.expectEqual(null, P.nextRead(state, .allow_margin));
        try std.testing.expect(opening.retry());
        try std.testing.expect(!opening.retry());
        try std.testing.expectEqual(.waiting, opening.presentation());
        state.opening = opening.presentation();
        state.opening_before = opening.before();
        state.opening_epoch = opening.epoch;
        const retry = P.request(.fill_above, state).?;
        try std.testing.expectEqual(fill.from, retry.from);
        try std.testing.expect(opening.receive(.fill_above, fill, false, false, 17, 32) == .stale);
        opening.failed(fill);
        try std.testing.expectEqual(.waiting, opening.presentation());
        try std.testing.expectEqual(48, opening.receive(.fill_above, retry, false, false, 17, 32).replace);
        try std.testing.expectEqual(.ready, opening.presentation());
        try std.testing.expect(!opening.retry());
    }
}

test "a sparse tail schedules known permissions before continuing even without geometry" {
    const P = Policy(u64);
    for (std.enums.values(Presentation)) |phase| {
        for ([_]bool{ false, true }) |geometry| {
            var state: P.State = .{ .opening = phase, .opening_before = if (phase == .waiting) 33 else null, .geometry_ready = geometry, .at_end = true, .now_ns = 0, .scan_due_ns = 1, .action_named = true };
            const expected_read: ?Read = if (phase == .waiting) .fill_above else null;
            try std.testing.expectEqual(Read.permission, P.nextRead(state, .defer_margin).?);
            state.choice_open = true;
            try std.testing.expectEqual(expected_read, P.nextRead(state, .defer_margin));
            state.choice_open = false;
            state.submission = true;
            try std.testing.expectEqual(expected_read, P.nextRead(state, .defer_margin));
        }
    }
}
