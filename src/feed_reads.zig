const std = @import("std");
const reading = @import("session_reading.zig");
const activity = @import("activity_read.zig");
const feed = @import("widgets/Feed.zig");
const ReadPhase = @import("session_departure.zig").ReadPhase;

pub const scanDue = reading.scanDue;
pub const scan_interval_ns = reading.scan_interval_ns;

pub const Prefetch = enum { allow_margin, defer_margin };

/// Who paces the open chat's scans: itself, host_link, or a read host_link owes it now.
pub const Pacing = enum { own, linked, owed };

/// New rows a scan added below the view while the reader was not following the end. The count
/// shows beside the feed until the reader follows the end again or jumps there.
pub const Unseen = struct {
    count: usize = 0,

    /// `scanned`: a scan added `rows` new rows. `viewed`: the view moved or drew. `jumped`: the
    /// reader jumped to the end, or an opening read reset the feed.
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

    /// The phase the read runs in: a fill reads only to prepare the page, so its failure is a preparation failure;
    /// an opening or a scan reads the chat's activity, whose failure is the chat's.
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
        pub const State = struct {
            opening: bool,
            now_ns: i96,
            scan_due_ns: i96,
            need: feed.Feed(Cursor).Need = .none,
            geometry_ready: bool = true,
            hint_due: bool = false,
            at_end: bool,
            low: ?Cursor = null,
            high: ?Cursor = null,
            scan: Cycle = .{},
            window_provisional: ?Cursor = null,
            window_continuing: bool = false,
            /// The window's last row holds a piece of a long item with more pieces after it.
            high_continues: bool = false,
            /// The window's first row holds a later piece of a long item.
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
                return .{ .blocked = switch (read) {
                    .fill_above => .{ .above = page.started_from },
                    .fill_below => .{ .below = page.started_from },
                    else => return self,
                } };
            }

            pub fn observe(self: Fills, state: State) Fills {
                return if (state.opening or !std.meta.eql(self.blocked, state.demand())) .{} else self;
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
            if (state.opening) return .opening;
            if (state.now_ns >= state.scan_due_ns) return .scan;
            if (state.action_named and !state.choice_open and !state.submission) return .permission;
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
            limit: u8 = activity.ActivityPage.items,
            started_from: ?Cursor,
            from: ?Cursor,
            novelty_after: ?Cursor = null,
            replace_from: ?Cursor = null,
            continuing: bool = false,
            /// Reads the next piece of the long item at `from` from the reader's pieces, not a Host page.
            piece: bool = false,
        };

        pub const Cycle = struct {
            cursor: ?Cursor = null,
            catchup: ?struct { end: u64, novelty_after: ?Cursor } = null,

            pub fn page(self: Cycle, provisional: ?Cursor) Page {
                var result = forward(self.cursor, provisional, .all, self.catchup != null);
                if (self.catchup) |sweep| result.novelty_after = sweep.novelty_after;
                return result;
            }

            pub fn landed(self: Cycle, asked: Page, cursor: ?Cursor, end: ?u64) Cycle {
                if (asked.kinds != .all) return self;
                return .{ .cursor = cursor, .catchup = if (end) |frozen| .{ .end = frozen, .novelty_after = asked.novelty_after } else null };
            }
        };

        /// Where the chat's scans stand and when the next one is due.
        pub const Pace = struct {
            cycle: Cycle = .{},
            next_ns: i96 = 0,

            pub const Event = union(enum) {
                /// Scan at the next chance.
                poll_now,
                /// Scan no more until something asks: the chat has nothing to read.
                hold,
                /// A scan landed at this cursor; the next waits its interval unless a status is owed.
                landed: struct { asked: Page, position: u64, ordinal: ?u64, end: ?u64, now_ns: i96, status_owed: bool },
            };

            pub fn update(self: *Pace, event: Event) void {
                switch (event) {
                    .poll_now => self.next_ns = 0,
                    .hold => self.next_ns = std.math.maxInt(i96),
                    .landed => |landed| {
                        const cursor: ?Cursor = if (landed.position != 0) .{ .position = landed.position, .ordinal = landed.ordinal orelse std.math.maxInt(u64) } else null;
                        self.cycle = self.cycle.landed(landed.asked, cursor, landed.end);
                        self.next_ns = scanDue(landed.now_ns, landed.status_owed);
                    },
                }
            }

            /// When the next scan is due. An unfinished catch-up sweep goes on the chat's own pace.
            /// Otherwise a read host_link owes is due at once, and while host_link reads this chat it
            /// paces the polls, so only a scan asked for now goes on the chat's own; when no Overview
            /// links the chat, or the link cannot read, the chat polls on its own schedule.
            pub fn due(self: Pace, pacing: Pacing) i96 {
                if (self.cycle.catchup != null) return self.next_ns;
                return switch (pacing) {
                    .owed => 0,
                    .linked => if (self.next_ns == 0) 0 else std.math.maxInt(i96),
                    .own => self.next_ns,
                };
            }

            /// The scan cycle the feed policy plans the next scan from.
            pub fn scanCycle(self: Pace) Cycle {
                return self.cycle;
            }

            /// Whether a catch-up sweep the last scan left unfinished still runs.
            pub fn sweeping(self: Pace) bool {
                return self.cycle.catchup != null;
            }

            /// The cursor the next scan reads from: the last landed row, and a sweep's frozen end.
            pub fn at(self: Pace) struct { position: u64, ordinal: ?u64, end: ?u64 } {
                const cursor = self.cycle.cursor;
                return .{
                    .position = if (cursor) |landed| landed.position else 0,
                    .ordinal = if (cursor) |landed| if (landed.ordinal == std.math.maxInt(u64)) null else landed.ordinal else null,
                    .end = if (self.cycle.catchup) |sweep| sweep.end else null,
                };
            }
        };

        pub fn isNew(page: Page, key: Cursor) bool {
            return page.novelty_after == null or key.order(page.novelty_after.?) == .gt;
        }

        pub fn request(read: Read, state: State) ?Page {
            return switch (read) {
                .opening => .{ .direction = .backward, .kinds = .all, .started_from = null, .from = null },
                .fill_above => .{ .direction = .backward, .kinds = .visible, .started_from = state.low, .from = state.low, .piece = state.low_continued },
                .scan => state.scan.page(state.window_provisional),
                .fill_below => if (state.high_continues)
                    .{ .direction = .forward, .kinds = .visible, .started_from = state.high, .from = state.high, .novelty_after = state.high, .piece = true }
                else
                    forward(state.high, state.window_provisional, .visible, state.window_continuing),
                .permission, .hint => null,
            };
        }

        fn forward(edge: ?Cursor, first_provisional: ?Cursor, kinds: @FieldType(Page, "kinds"), continuing: bool) Page {
            return .{
                .direction = .forward,
                .kinds = kinds,
                .started_from = edge,
                .from = if (continuing) edge else first_provisional orelse edge,
                .novelty_after = edge,
                .replace_from = first_provisional,
                .continuing = continuing,
            };
        }

        pub fn forwardAttaches(started_from: ?Cursor, replace_from: ?Cursor, window_high: ?Cursor, window_provisional: ?Cursor) bool {
            return std.meta.eql(started_from, window_high) and std.meta.eql(replace_from, window_provisional);
        }

        pub fn applies(read: Read, started_from: ?Cursor, replace_from: ?Cursor, edge_now: ?Cursor, window_provisional: ?Cursor) bool {
            return switch (read) {
                .fill_above => std.meta.eql(started_from, edge_now),
                .fill_below => forwardAttaches(started_from, replace_from, edge_now, window_provisional),
                .opening, .scan, .permission, .hint => true,
            };
        }

        pub const Scan = struct {
            rows: union(enum) { append, count_only: usize },
        };

        pub fn applyScan(window_high: ?Cursor, scan_start: ?Cursor, replace_from: ?Cursor, window_provisional: ?Cursor, rows: usize) Scan {
            return .{ .rows = if (forwardAttaches(scan_start, replace_from, window_high, window_provisional)) .append else .{ .count_only = rows } };
        }

        /// The window a landed page meets: its edges and first provisional row when the page lands.
        pub const Window = struct { low: ?Cursor, high: ?Cursor, provisional: ?Cursor, high_continues: bool = false };

        /// How a landed page goes into the window, decided before any row is inserted.
        pub const Stage = struct {
            /// What the window drops before the rows go in; a reveal also decides row order and settle.
            start: union(enum) { append, opening, replace_from: Cursor, reveal: Reveal },
            backward: bool,

            pub const Reveal = struct {
                key: Cursor,
                /// The revealed row's index in the page, inserted first so the rows around it grow outward.
                target: usize,
                /// The page began at the start of the feed.
                first_page: bool,
            };

            pub fn revealed(self: Stage) ?Cursor {
                return if (self.start == .reveal) self.start.reveal.key else null;
            }

            /// The page row to insert at `step`, and whether it goes above the rows already in.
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
            /// The window moved past the page's edge, so the page is stale.
            stale,
            /// A scan that no longer attaches: only its new rows are counted.
            count_only,
            stage: Stage,
        };

        /// Decides how a landed page meets the window. `rows` are the page's rows in page order, each with a `key`.
        pub fn land(read: Read, page: Page, reveal: ?Cursor, window: Window, rows: anytype) error{ActivityTargetMissing}!Landing {
            const edge = if (read == .fill_above) window.low else window.high;
            if (reveal == null and !applies(read, page.started_from, page.replace_from, edge, window.provisional)) return .stale;
            // New rows never attach below a long item whose later pieces are still to load.
            if (read == .scan and (window.high_continues or applyScan(window.high, page.started_from, page.replace_from, window.provisional, 0).rows == .count_only)) return .count_only;
            const backward = page.direction == .backward;
            if (reveal) |key| {
                for (rows, 0..) |each, index| if (each.key.order(key) == .eq)
                    return .{ .stage = .{ .start = .{ .reveal = .{ .key = key, .target = index, .first_page = page.started_from == null } }, .backward = backward } };
                return error.ActivityTargetMissing;
            }
            return .{ .stage = .{
                .start = if (read == .opening) .opening else if (page.replace_from != null and !page.continuing and read != .fill_above) .{ .replace_from = page.replace_from.? } else .append,
                .backward = backward,
            } };
        }
    };
}

pub const Jump = enum { follow, keep_frame };

/// Whether a chat owes an opening read, which replaces the feed with its newest page. The chat
/// changes it only through these two functions.
pub const Opening = struct {
    owed: bool = true,

    pub const Event = union(enum) {
        /// A new chat with no session yet has nothing to open.
        draft,
        accepted_message,
        created,
        landed: Read,
    };

    pub fn on(self: *Opening, event: Event) void {
        self.owed = switch (event) {
            .draft => false,
            .accepted_message, .created => true,
            .landed => |read| self.owed and read != .opening,
        };
    }

    /// At the end the feed follows new rows; elsewhere it keeps its frame until an opening read replaces it.
    pub fn jumpToEnd(self: *Opening, at_end: bool) Jump {
        self.owed = self.owed or !at_end;
        return if (at_end) .follow else .keep_frame;
    }

    pub fn owing(self: *const Opening) bool {
        return self.owed;
    }

    /// The feed read a page takes: the owed opening read on an activity page, otherwise a scan.
    pub fn feedRead(self: *const Opening, activity_page: bool) Read {
        return if (self.owed and activity_page) .opening else .scan;
    }
};

/// What a whole-chat page takes from the chat's Current facts, or null when it reads none. The line follows every
/// change to the chat and every opening of the status page; the background rows follow every change and every read
/// while their list is open; the status reads whole on opening, against what is shown while watched, and otherwise is
/// taken plain whenever Current is read.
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
        // Opening wins over watching: an opening status read draws whole.
        .{ .asked = .{ .line_stale = false, .open_status = true, .watch_status = true, .read_tools = false }, .take = .{ .line = true, .tools = false, .status = .open } },
        .{ .asked = .{ .line_stale = false, .open_status = false, .watch_status = true, .read_tools = true }, .take = .{ .line = false, .tools = true, .status = .watch } },
        .{ .asked = .{ .line_stale = true, .open_status = false, .watch_status = true, .read_tools = true }, .take = .{ .line = true, .tools = true, .status = .watch } },
        .{ .asked = .{ .line_stale = true, .open_status = true, .watch_status = true, .read_tools = true }, .take = .{ .line = true, .tools = true, .status = .open } },
    };
    for (cases) |case| try std.testing.expectEqual(case.take, CurrentTake.of(case.asked));
}

test "feed_reads owes an opening read from acceptance, creation and a jump away from the end until one lands" {
    for ([_]bool{ false, true }) |owed| {
        const cases = [_]struct { event: Opening.Event, after: bool }{
            .{ .event = .draft, .after = false },
            .{ .event = .accepted_message, .after = true },
            .{ .event = .created, .after = true },
        };
        for (cases) |case| {
            var opening: Opening = .{ .owed = owed };
            opening.on(case.event);
            try std.testing.expectEqual(case.after, opening.owed);
        }
        for (std.enums.values(Read)) |read| {
            var opening: Opening = .{ .owed = owed };
            opening.on(.{ .landed = read });
            try std.testing.expectEqual(owed and read != .opening, opening.owed);
        }
        for ([_]bool{ false, true }) |at_end| {
            var opening: Opening = .{ .owed = owed };
            try std.testing.expectEqual(@as(Jump, if (at_end) .follow else .keep_frame), opening.jumpToEnd(at_end));
            try std.testing.expectEqual(owed or !at_end, opening.owed);
        }
    }
}

test "feed_reads takes the owed opening read only on an activity page" {
    const cases = [_]struct { owed: bool, activity: bool, read: Read }{
        .{ .owed = false, .activity = false, .read = .scan },
        .{ .owed = false, .activity = true, .read = .scan },
        .{ .owed = true, .activity = false, .read = .scan },
        .{ .owed = true, .activity = true, .read = .opening },
    };
    for (cases) |case| {
        const opening: Opening = .{ .owed = case.owed };
        try std.testing.expectEqual(case.read, opening.feedRead(case.activity));
        try std.testing.expectEqual(case.owed, opening.owing());
    }
}

test "feed_reads policy: opening, fair fills, stale edges, live scan, jump and provisional replay" {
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
    const provisional: Key = .{ .position = 20, .ordinal = 1 };
    var state: P.State = .{ .opening = true, .now_ns = 0, .scan_due_ns = 0, .at_end = true, .action_named = true };

    for ([_]F.Need{ .none, .{ .viewport = .above }, .{ .viewport = .below }, .{ .margin = .above }, .{ .margin = .below } }) |need| {
        state.need = need;
        try std.testing.expectEqual(Read.opening, P.nextRead(state, .allow_margin).?);
    }
    state.low = low;
    state.high = high;
    state.scan.cursor = .{ .position = 40 };
    state.window_provisional = provisional;
    const opening = P.request(.opening, state).?;
    try std.testing.expect(opening.direction == .backward and opening.kinds == .all);
    try std.testing.expect(opening.from == null and opening.replace_from == null);
    try std.testing.expectEqual(@as(u8, 16), opening.limit);

    state.opening = false;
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
    try std.testing.expect(above.replace_from == null);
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
        try std.testing.expect(P.applies(read, high, null, high, null));
        const changed = [_]?Key{ low, null, .{ .position = 30, .ordinal = 3 } };
        for (changed) |edge| try std.testing.expect(!P.applies(read, high, null, edge, null));
        try std.testing.expect(P.applies(read, null, null, null, null));
        try std.testing.expect(!P.applies(read, null, null, high, null));
    }
    for ([_]Read{ .scan, .opening, .permission }) |read| try std.testing.expect(P.applies(read, high, null, low, null));
    for ([_]usize{ 0, 7 }) |rows| {
        const attached = P.applyScan(high, high, null, null, rows);
        try std.testing.expect(attached.rows == .append);
        const detached = P.applyScan(low, high, null, null, rows);
        try std.testing.expectEqual(rows, detached.rows.count_only);
        const ordinal_changed = P.applyScan(.{ .position = 30, .ordinal = 1 }, high, null, null, rows);
        try std.testing.expectEqual(rows, ordinal_changed.rows.count_only);
    }
    try std.testing.expect(P.applyScan(null, null, null, null, 0).rows == .append);
    try std.testing.expectEqual(@as(usize, 7), P.applyScan(null, high, null, null, 7).rows.count_only);
    var jumped: Opening = .{ .owed = false };
    _ = jumped.jumpToEnd(false);
    state.opening = jumped.owed;
    try std.testing.expectEqual(Read.opening, P.nextRead(state, .allow_margin).?);

    const independent_scan = P.request(.scan, state).?;
    try std.testing.expect(std.meta.eql(state.scan.cursor, independent_scan.started_from));
    try std.testing.expect(std.meta.eql(state.window_provisional, independent_scan.from));
    try std.testing.expectEqual(@as(usize, 2), P.applyScan(state.high, independent_scan.started_from, independent_scan.replace_from, state.window_provisional, 2).rows.count_only);
    const independent_fill = P.request(.fill_below, state).?;
    try std.testing.expect(std.meta.eql(state.high, independent_fill.started_from));
    try std.testing.expect(std.meta.eql(state.window_provisional, independent_fill.from));

    for ([_]Read{ .scan, .fill_below }) |read| {
        state.scan.cursor = high;
        state.window_provisional = provisional;
        const page = P.request(read, state).?;
        try std.testing.expect(page.direction == .forward);
        try std.testing.expectEqual(read == .scan, page.kinds == .all);
        try std.testing.expect(std.meta.eql(@as(?Key, provisional), page.from));
        try std.testing.expect(std.meta.eql(@as(?Key, provisional), page.replace_from));
        try std.testing.expect(std.meta.eql(@as(?Key, high), page.started_from));
        try std.testing.expect(P.applyScan(high, page.started_from, page.replace_from, state.window_provisional, 2).rows == .append);
        state.window_provisional = null;
        const settled = P.request(read, state).?;
        try std.testing.expect(std.meta.eql(@as(?Key, high), settled.from));
        try std.testing.expect(settled.replace_from == null);
    }
    try std.testing.expect(P.request(.permission, state) == null);

    state = .{ .opening = false, .now_ns = 0, .scan_due_ns = 1, .at_end = true };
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
            var state: P.State = .{ .opening = false, .now_ns = 0, .scan_due_ns = 1, .at_end = false, .low = 10, .high = 20, .need = need, .geometry_ready = geometry, .hint_due = hint_due, .selection_held = selection };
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
            state.opening = true;
            try std.testing.expectEqual(Read.opening, P.nextRead(state, .allow_margin).?);
        };
    }
}

test "feed_reads forward attachment domain for scan and fill_below" {
    const P = Policy(u64);
    const cases = [_]struct { replace_from: ?u64 = 20, current: ?u64, high: u64, attach: bool }{
        .{ .current = 20, .high = 30, .attach = true },
        .{ .current = 20, .high = 31, .attach = false },
        .{ .current = null, .high = 30, .attach = false },
        .{ .current = null, .high = 31, .attach = false },
        .{ .current = 21, .high = 30, .attach = false },
        .{ .current = 21, .high = 31, .attach = false },
        .{ .replace_from = null, .current = null, .high = 30, .attach = true },
        .{ .replace_from = null, .current = null, .high = 31, .attach = false },
        .{ .replace_from = null, .current = 20, .high = 30, .attach = false },
        .{ .replace_from = null, .current = 20, .high = 31, .attach = false },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("forward attachment case {d}: {any}\n", .{ index, case });
        try std.testing.expectEqual(case.attach, P.forwardAttaches(30, case.replace_from, case.high, case.current));
        for ([_]Read{ .scan, .fill_below }) |read| {
            errdefer std.debug.print("forward read: {s}\n", .{@tagName(read)});
            const page = P.request(read, .{
                .opening = false,
                .now_ns = 0,
                .scan_due_ns = 0,
                .at_end = false,
                .high = 30,
                .scan = .{ .cursor = 30 },
                .window_provisional = case.replace_from,
            }).?;
            const applies = P.applies(read, page.started_from, page.replace_from, case.high, case.current);
            switch (read) {
                .scan => {
                    try std.testing.expect(applies);
                    const result = P.applyScan(case.high, page.started_from, page.replace_from, case.current, 7);
                    try std.testing.expectEqual(case.attach, result.rows == .append);
                    if (!case.attach) try std.testing.expectEqual(@as(usize, 7), result.rows.count_only);
                },
                .fill_below => try std.testing.expectEqual(case.attach, applies),
                else => unreachable,
            }
        }
        try std.testing.expect(P.applies(.fill_above, 10, case.replace_from, 10, case.current));
        try std.testing.expect(!P.applies(.fill_above, 10, case.replace_from, 11, case.current));
    }
}

test "feed_reads continues a paginated provisional replay without restarting or replacing twice" {
    const P = Policy(u64);
    for ([_]Read{ .scan, .fill_below }) |read| {
        var state: P.State = .{ .opening = false, .now_ns = 0, .scan_due_ns = 1, .at_end = false, .high = 30, .scan = .{ .cursor = 30 }, .window_provisional = 10 };
        const first = P.request(read, state).?;
        try std.testing.expectEqual(@as(?u64, 10), first.from);
        try std.testing.expect(!first.continuing);
        state.window_continuing = true;
        state.scan.catchup = .{ .end = 40, .novelty_after = 30 };
        const next = P.request(read, state).?;
        try std.testing.expectEqual(@as(?u64, 30), next.from);
        try std.testing.expectEqual(@as(?u64, 10), next.replace_from);
        try std.testing.expect(next.continuing);
        try std.testing.expect(P.forwardAttaches(next.started_from, next.replace_from, state.high, state.window_provisional));
    }
}

test "feed_reads holds fills during selection without holding scans or permission" {
    const P = Policy(u64);
    for (std.enums.values(feed.Feed(u64).Side)) |side| {
        for ([_]@FieldType(P.State, "need"){ .{ .viewport = side }, .{ .margin = side } }) |need| {
            for (std.enums.values(Prefetch)) |prefetch| {
                for ([_]bool{ false, true }) |at_end| for ([_]bool{ false, true }) |held| {
                    var state: P.State = .{ .opening = false, .now_ns = 0, .scan_due_ns = 1, .need = need, .at_end = at_end, .selection_held = held };
                    const admitted = !held and !(side == .below and at_end) and (need == .viewport or prefetch == .allow_margin);
                    const fill: Read = if (side == .above) .fill_above else .fill_below;
                    try std.testing.expectEqual(if (admitted) @as(?Read, fill) else null, P.nextRead(state, prefetch));
                    state.action_named = true;
                    try std.testing.expectEqual(Read.permission, P.nextRead(state, prefetch).?);
                    state.now_ns = state.scan_due_ns;
                    try std.testing.expectEqual(Read.scan, P.nextRead(state, prefetch).?);
                    state.opening = true;
                    try std.testing.expectEqual(Read.opening, P.nextRead(state, prefetch).?);
                };
            }
        }
    }
}

test "feed_reads scan cycle keeps novelty independent of replay pagination" {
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
        const provisional: Key = .{ .position = 1 };
        for ([_]u64{ 8, 16, 24 }, 0..) |position, index| {
            const page = cycle.page(provisional);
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
        try std.testing.expectEqualDeep(@as(?Key, .{ .position = 24 }), cycle.page(provisional).novelty_after);
        cycle = cycle.landed(.{ .direction = .backward, .kinds = .all, .started_from = null, .from = null }, .{ .position = 40 }, null);
        try std.testing.expectEqualDeep(@as(?Key, .{ .position = 40 }), cycle.page(provisional).novelty_after);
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
        due: [3]i96, // own, linked, owed
        at: struct { position: u64, ordinal: ?u64, end: ?u64 } = .{ .position = 0, .ordinal = null, .end = null },
    };
    const landed = struct {
        fn at(page: P.Page, position: u64, ordinal: ?u64, end: ?u64, status_owed: bool) P.Pace.Event {
            return .{ .landed = Landed{ .asked = page, .position = position, .ordinal = ordinal, .end = end, .now_ns = 10, .status_owed = status_owed } };
        }
    }.at;
    const cases = [_]Case{
        .{ .events = &.{}, .next_ns = 0, .due = .{ 0, 0, 0 } },
        .{ .events = &.{.hold}, .next_ns = max, .due = .{ max, max, 0 } },
        .{ .events = &.{ .hold, .poll_now }, .next_ns = 0, .due = .{ 0, 0, 0 } },
        .{ .events = &.{landed(all, 7, 2, null, false)}, .next_ns = scanDue(10, false), .due = .{ scanDue(10, false), max, 0 }, .at = .{ .position = 7, .ordinal = 2, .end = null } },
        .{ .events = &.{landed(all, 7, 2, null, true)}, .next_ns = scanDue(10, true), .due = .{ scanDue(10, true), if (scanDue(10, true) == 0) 0 else max, 0 }, .at = .{ .position = 7, .ordinal = 2, .end = null } },
        .{ .events = &.{landed(all, 7, null, null, false)}, .next_ns = scanDue(10, false), .due = .{ scanDue(10, false), max, 0 }, .at = .{ .position = 7, .ordinal = null, .end = null } },
        .{ .events = &.{landed(all, 0, 3, null, false)}, .next_ns = scanDue(10, false), .due = .{ scanDue(10, false), max, 0 } },
        .{ .events = &.{landed(all, 7, 2, 20, false)}, .next_ns = scanDue(10, false), .due = .{ scanDue(10, false), scanDue(10, false), scanDue(10, false) }, .at = .{ .position = 7, .ordinal = 2, .end = 20 } },
        .{ .events = &.{ landed(all, 7, 2, 20, false), landed(all, 9, 1, null, false) }, .next_ns = scanDue(10, false), .due = .{ scanDue(10, false), max, 0 }, .at = .{ .position = 9, .ordinal = 1, .end = null } },
        .{ .events = &.{ landed(all, 7, 2, null, false), landed(visible, 40, 1, 50, false) }, .next_ns = scanDue(10, false), .due = .{ scanDue(10, false), max, 0 }, .at = .{ .position = 7, .ordinal = 2, .end = null } },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        var pace: P.Pace = .{};
        for (case.events) |event| pace.update(event);
        try std.testing.expectEqual(case.next_ns, pace.next_ns);
        for ([_]Pacing{ .own, .linked, .owed }, case.due) |pacing, due| try std.testing.expectEqual(due, pace.due(pacing));
        try std.testing.expectEqual(case.at.end != null, pace.sweeping());
        const at = pace.at();
        try std.testing.expectEqual(case.at.position, at.position);
        try std.testing.expectEqual(case.at.ordinal, at.ordinal);
        try std.testing.expectEqual(case.at.end, at.end);
    }
}

test "feed_reads failed fills wait for edge intent without starving live scans or approval" {
    const Key = struct { position: u64, ordinal: u64 = 0 };
    const P = Policy(Key);
    for ([_]Read{ .fill_above, .fill_below }) |read| {
        const down = read == .fill_below;
        var state: P.State = .{ .opening = false, .now_ns = 0, .scan_due_ns = 1, .at_end = false, .low = .{ .position = 10 }, .high = .{ .position = 30 }, .need = .{ .viewport = if (down) .below else .above } };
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
        state.opening = true;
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
    const window: P.Window = .{ .low = .{ .position = 5 }, .high = .{ .position = 8 }, .provisional = null };
    const provisional: P.Window = .{ .low = window.low, .high = window.high, .provisional = .{ .position = 7 } };
    const moved: P.Window = .{ .low = .{ .position = 4 }, .high = .{ .position = 9 }, .provisional = null };
    const forward: P.Page = .{ .direction = .forward, .kinds = .all, .started_from = window.high, .from = window.high };
    const backward: P.Page = .{ .direction = .backward, .kinds = .visible, .started_from = window.low, .from = window.low };
    const opening: P.Page = .{ .direction = .backward, .kinds = .all, .started_from = null, .from = null };
    var replacing = forward;
    replacing.replace_from = .{ .position = 7 };
    var continuing = replacing;
    continuing.continuing = true;
    var backward_replacing = backward;
    backward_replacing.replace_from = .{ .position = 7 };
    var opening_replacing = opening;
    opening_replacing.replace_from = .{ .position = 7 };
    const middle: Key = .{ .position = 20 };

    // A fill whose edge moved is stale unless it reveals; a scan whose start moved only counts its rows, reveal or not.
    try std.testing.expectEqual(P.Landing.stale, try P.land(.fill_below, forward, null, moved, &rows));
    try std.testing.expectEqual(P.Landing.stale, try P.land(.fill_above, backward, null, moved, &rows));
    try std.testing.expectEqual(P.Landing.count_only, try P.land(.scan, forward, null, moved, &rows));
    try std.testing.expectEqual(P.Landing.count_only, try P.land(.scan, forward, middle, moved, &rows));
    try std.testing.expect(try P.land(.fill_below, forward, middle, moved, &rows) == .stage);
    try std.testing.expect(try P.land(.fill_above, backward, middle, moved, &rows) == .stage);
    try std.testing.expectError(error.ActivityTargetMissing, P.land(.fill_below, forward, .{ .position = 25 }, window, &rows));

    const Start = @FieldType(P.Stage, "start");
    const Case = struct { Read, P.Page, ?Key, P.Window, Start, bool, [3]usize, [3]bool };
    for ([_]Case{
        .{ .fill_below, forward, null, window, .append, false, .{ 0, 1, 2 }, .{ false, false, false } },
        .{ .fill_below, replacing, null, provisional, .{ .replace_from = .{ .position = 7 } }, false, .{ 0, 1, 2 }, .{ false, false, false } },
        .{ .fill_below, continuing, null, provisional, .append, false, .{ 0, 1, 2 }, .{ false, false, false } },
        .{ .fill_above, backward, null, window, .append, true, .{ 2, 1, 0 }, .{ true, true, true } },
        .{ .fill_above, backward_replacing, null, provisional, .append, true, .{ 2, 1, 0 }, .{ true, true, true } },
        .{ .opening, opening, null, window, .opening, true, .{ 2, 1, 0 }, .{ true, true, true } },
        .{ .opening, opening_replacing, null, provisional, .opening, true, .{ 2, 1, 0 }, .{ true, true, true } },
        .{ .scan, replacing, null, provisional, .{ .replace_from = .{ .position = 7 } }, false, .{ 0, 1, 2 }, .{ false, false, false } },
        .{ .scan, continuing, null, provisional, .append, false, .{ 0, 1, 2 }, .{ false, false, false } },
        .{ .fill_below, forward, middle, window, .{ .reveal = .{ .key = middle, .target = 1, .first_page = false } }, false, .{ 1, 0, 2 }, .{ false, true, false } },
        .{ .fill_below, opening, .{ .position = 30 }, window, .{ .reveal = .{ .key = .{ .position = 30 }, .target = 2, .first_page = true } }, true, .{ 2, 1, 0 }, .{ false, true, true } },
        .{ .fill_above, backward, .{ .position = 10 }, window, .{ .reveal = .{ .key = .{ .position = 10 }, .target = 0, .first_page = false } }, true, .{ 0, 1, 2 }, .{ false, false, false } },
        .{ .opening, opening_replacing, middle, provisional, .{ .reveal = .{ .key = middle, .target = 1, .first_page = true } }, true, .{ 1, 0, 2 }, .{ false, true, false } },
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
