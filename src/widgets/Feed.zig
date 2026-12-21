const std = @import("std");

pub fn Feed(comptime Key: type) type {
    return struct {
        const Self = @This();

        pub const Entry = struct { key: Key, lines: []const u32 };
        pub const Pin = struct { key: Key, line: u32 = 0, row: u32 = 0 };
        pub const Anchor = union(enum) {
            end,
            at: Pin,
        };
        pub const Event = union(enum) { follow, pin: Pin };
        pub const Edges = struct { start: bool, end: bool };
        pub const Side = enum { above, below };
        pub const Need = union(enum) { none, viewport: Side, margin: Side };
        pub const Visible = struct {
            first: usize,
            line: u32 = 0,
            row: u32 = 0,
            pad: u32 = 0,
        };
        pub const Trim = struct {
            drop_front: usize = 0,
            drop_back: usize = 0,

            pub fn dropsNothing(self: Trim) bool {
                return self.drop_front == 0 and self.drop_back == 0;
            }
        };
        pub const margin_screens = 1;
        pub const bank_screens = 4;

        anchor: Anchor = .end,
        banked_rows: i64 = 0,

        pub fn following(self: Self) bool {
            return self.anchor == .end;
        }

        pub fn apply(self: *Self, event: Event) void {
            switch (event) {
                .follow => {
                    self.anchor = .end;
                    self.banked_rows = 0;
                },
                .pin => |at| self.anchor = .{ .at = at },
            }
        }

        pub fn follow(self: *Self) void {
            self.apply(.follow);
        }

        pub fn visible(self: Self, entries: []const Entry, height: u32, edges: Edges) Visible {
            if (height == 0) return .{ .first = entries.len };
            const layout = self.measure(entries, height, edges);
            var view = locate(entries, layout.top);
            view.pad = layout.pad;
            return view;
        }

        fn pendingScroll(self: Self, edges: Edges) ?Side {
            if (self.banked_rows < 0 and !edges.start) return .above;
            if (self.banked_rows > 0 and !edges.end) return .below;
            return null;
        }

        pub fn need(self: Self, entries: []const Entry, height: u32, edges: Edges) Need {
            if (height == 0) return .none;
            if (self.pendingScroll(edges)) |side| return .{ .viewport = side };
            const layout = self.measure(entries, height, edges);
            if (layout.total - layout.top < height) {
                if ((layout.pad != 0 or layout.total == 0) and !edges.start) return .{ .viewport = .above };
                if (!edges.end) return .{ .viewport = .below };
            }
            const above = layout.top;
            const below = layout.total -| (layout.top + height);
            const margin = margin_screens * @as(u64, height);
            const want_above = above < margin and !edges.start;
            const want_below = below < margin and !edges.end;
            if (want_above and (!want_below or above <= below)) return .{ .margin = .above };
            return if (want_below) .{ .margin = .below } else .none;
        }

        pub fn scroll(self: *Self, entries: []const Entry, height: u32, rows: i32, edges: Edges) void {
            if (height == 0 or rows == 0) return;
            const same_direction = (rows < 0) == (self.banked_rows < 0);
            const amount = @as(i64, rows) + if (same_direction) self.banked_rows else 0;
            self.move(entries, height, amount, edges);
        }

        pub const Selection = union(enum) { reveal: ?u32, click: Visible };

        pub fn show(self: *Self, entries: []const Entry, height: u32, key: Key, selection: Selection, edges: Edges) void {
            if (height == 0) return;
            var start: u64 = 0;
            const index = for (entries, 0..) |entry, i| {
                if (order(entry.key, key) == .eq) break i;
                start += entryRows(entry);
            } else return;
            const entry = entries[index];
            if (entry.lines.len == 0) return;
            const layout = self.measure(entries, height, edges);
            switch (selection) {
                .click => |drawn| {
                    if (index < drawn.first) return;
                    if (index == drawn.first) start += offset(entry, drawn.line, drawn.row);
                },
                .reveal => |line| {
                    var rows = entryRows(entry);
                    if (line) |part| if (rows > height and part < entry.lines.len) {
                        start += offset(entry, part, 0);
                        rows = entry.lines[part];
                    };
                    if (start < layout.top or start + rows > layout.top + height) {
                        const top = if (start < layout.top or rows > height) start else start + rows - height;
                        self.banked_rows = 0;
                        return self.move(entries, height, @as(i64, @intCast(top)) - @as(i64, @intCast(layout.top)), edges);
                    }
                },
            }
            if (layout.top <= start and start < layout.requested) self.pinAt(entries, start);
        }

        pub fn prepend(self: *Self, entries: []const Entry, height: u32, edges: Edges) void {
            self.spend(entries, height, edges, .above);
        }

        pub fn append(self: *Self, entries: []const Entry, height: u32, edges: Edges) void {
            self.spend(entries, height, edges, .below);
        }

        pub fn replace(self: *Self, entry: Entry) void {
            if (self.anchor == .at and order(self.anchor.at.key, entry.key) == .eq) {
                const point = clamp(entry.lines, self.anchor.at.line, self.anchor.at.row);
                self.anchor.at.line = point.line;
                self.anchor.at.row = point.row;
            }
        }

        pub fn trim(self: Self, entries: []const Entry, height: u32, max_entries: usize, edges: Edges) Trim {
            var result: Trim = .{};
            if (height == 0 or entries.len <= max_entries) return result;
            const layout = self.measure(entries, height, edges);
            const margin = margin_screens * @as(u64, height);
            const pending = self.pendingScroll(edges);
            const keep_start = if (pending == .below) layout.top else layout.top -| margin;
            const keep_end = @min(layout.total, layout.top + height + if (pending == .above) 0 else margin);
            var front: u64 = 0;
            var back = layout.total;
            var first_rows = entryRows(entries[0]);
            var last_rows = entryRows(entries[entries.len - 1]);
            while (entries.len - result.drop_front - result.drop_back > max_entries) {
                const can_front = front < keep_start and front + first_rows <= keep_start;
                const can_back = back > keep_end and back - last_rows >= keep_end;
                if (!can_front and !can_back) break;
                if (can_front and (!can_back or layout.top - front >= back -| (layout.top + height))) {
                    front += first_rows;
                    result.drop_front += 1;
                    first_rows = entryRows(entries[result.drop_front]);
                } else {
                    back -= last_rows;
                    result.drop_back += 1;
                    last_rows = entryRows(entries[entries.len - result.drop_back - 1]);
                }
            }
            return result;
        }

        pub fn releaseOpposite(self: *Self, entries: []const Entry, height: u32, edges: Edges, side: Side) bool {
            if (height == 0 or entries.len < 2 or self.pendingScroll(edges) != side) return false;
            self.spend(entries, height, edges, side);
            if (self.pendingScroll(edges) != side) return false;
            if (side == .above) return true;
            const layout = self.measure(entries, height, edges);
            const first = entryRows(entries[0]);
            if (layout.top >= first or entries[1].lines.len == 0) return true;
            const moved = @min(@as(u64, @intCast(self.banked_rows)), first - layout.top);
            const target = layout.top + moved;
            if (target < layout.total) self.pinAt(entries, target);
            self.banked_rows -= @intCast(moved);
            return target == first;
        }

        fn spend(self: *Self, entries: []const Entry, height: u32, edges: Edges, side: Side) void {
            if (height == 0 or self.banked_rows == 0) return;
            if ((self.banked_rows < 0) != (side == .above)) return;
            self.move(entries, height, self.banked_rows, edges);
        }

        fn move(self: *Self, entries: []const Entry, height: u32, rows: i64, edges: Edges) void {
            const layout = self.measure(entries, height, edges);
            const up = rows < 0;
            const amount: u64 = @intCast(if (up) -rows else rows);
            const bottom = layout.bottom;
            const available = if (up) layout.top else bottom -| layout.top;
            const moved = @min(amount, available);
            const target = if (up) layout.top - moved else layout.top + moved;
            const true_edge = if (up) edges.start else edges.end;
            const extra: i64 = @intCast(if (true_edge) 0 else @min(amount - moved, bank_screens * @as(u64, height)));
            self.banked_rows = if (up) -extra else extra;
            if (layout.total == 0) return;
            if (!up and target >= bottom and edges.end) return self.apply(.follow);
            self.pinAt(entries, target);
        }

        fn pinAt(self: *Self, entries: []const Entry, position: u64) void {
            const view = locate(entries, position);
            self.apply(.{ .pin = .{ .key = entries[view.first].key, .line = view.line, .row = view.row } });
        }

        const Layout = struct { requested: u64, top: u64, bottom: u64, total: u64, pad: u32 };
        const Point = struct { line: u32, row: u32 };

        fn clamp(lines: []const u32, line: u32, row: u32) Point {
            if (lines.len == 0) return .{ .line = 0, .row = 0 };
            std.debug.assert(lines.len <= std.math.maxInt(u32));
            const selected: u32 = @intCast(@min(line, lines.len - 1));
            std.debug.assert(lines[selected] > 0);
            return .{ .line = selected, .row = @min(row, lines[selected] - 1) };
        }

        fn entryRows(entry: Entry) u64 {
            var total: u64 = 0;
            for (entry.lines) |rows| {
                std.debug.assert(rows > 0);
                total += rows;
            }
            return total;
        }

        fn offset(entry: Entry, line: u32, row: u32) u64 {
            const point = clamp(entry.lines, line, row);
            var result: u64 = point.row;
            for (entry.lines[0..point.line]) |rows| result += rows;
            return result;
        }

        fn measure(self: Self, entries: []const Entry, height: u32, edges: Edges) Layout {
            var total: u64 = 0;
            var top: ?u64 = null;
            for (entries) |entry| {
                if (entry.lines.len != 0 and self.anchor == .at and top == null and order(entry.key, self.anchor.at.key) != .lt)
                    top = total + offset(entry, self.anchor.at.line, self.anchor.at.row);
                total += entryRows(entry);
            }
            const bottom = total -| height;
            const requested = top orelse fallback: {
                if (self.following() or total == 0) break :fallback bottom;
                var last_index = entries.len - 1;
                while (entries[last_index].lines.len == 0) last_index -= 1;
                const last = entries[last_index];
                break :fallback total - entryRows(last) + offset(last, self.anchor.at.line, self.anchor.at.row);
            };
            const align_end = self.following() or edges.end;
            return .{
                .requested = requested,
                .top = if (align_end) @min(requested, bottom) else requested,
                .bottom = bottom,
                .total = total,
                .pad = if (align_end) @intCast(height -| total) else 0,
            };
        }

        fn locate(entries: []const Entry, position: u64) Visible {
            var row = position;
            for (entries, 0..) |entry, index| {
                for (entry.lines, 0..) |rows, line| {
                    if (row < rows) return .{ .first = index, .line = @intCast(line), .row = @intCast(row) };
                    row -= rows;
                }
            }
            return .{ .first = entries.len };
        }

        fn order(a: Key, b: Key) std.math.Order {
            return switch (@typeInfo(Key)) {
                .int => std.math.order(a, b),
                else => Key.order(a, b),
            };
        }
    };
}

test "Feed domain: a full window releases the opposite edge only after scrolling through its visible rows" {
    const F = Feed(i32);
    const entries: []const F.Entry = &.{ .{ .key = 1, .lines = &.{3} }, .{ .key = 2, .lines = &.{1} } };
    const edges: F.Edges = .{ .start = false, .end = false };
    var feed: F = .{ .anchor = .{ .at = .{ .key = 1 } } };
    try std.testing.expect(!feed.releaseOpposite(entries, 10, edges, .above));
    try std.testing.expect(!feed.releaseOpposite(entries, 10, edges, .below));
    for (1..4) |step| {
        feed.scroll(entries, 10, 1, edges);
        try std.testing.expect(!feed.releaseOpposite(entries, 10, edges, .above));
        try std.testing.expectEqual(step == 3, feed.releaseOpposite(entries, 10, edges, .below));
        const view = feed.visible(entries, 10, edges);
        try std.testing.expectEqual(step / 3, view.first);
        try std.testing.expectEqual(step % 3, view.row);
    }
    feed.scroll(entries, 10, -4, edges);
    try std.testing.expect(feed.releaseOpposite(entries, 10, edges, .above));
    const older: []const F.Entry = &.{ .{ .key = 0, .lines = &.{2} }, entries[0] };
    feed.prepend(older, 10, edges);
    try std.testing.expectEqualDeep(F.Visible{ .first = 0, .row = 1 }, feed.visible(older, 10, edges));
}

test "Feed domain: layout, margins, scrolling, edits, resize and trimming" {
    const F = Feed(i32);
    const middle: F.Anchor = .{ .at = .{ .key = 20, .line = 1, .row = 1 } };
    const base: []const F.Entry = &.{ .{ .key = 20, .lines = &.{ 1, 4 } }, .{ .key = 30, .lines = &.{3} } };
    const prepended: []const F.Entry = &.{ .{ .key = 10, .lines = &.{4} }, .{ .key = 20, .lines = &.{ 1, 4 } }, .{ .key = 30, .lines = &.{3} } };
    const appended: []const F.Entry = &.{ .{ .key = 20, .lines = &.{ 1, 4 } }, .{ .key = 30, .lines = &.{3} }, .{ .key = 40, .lines = &.{6} } };
    const both: []const F.Entry = &.{ .{ .key = 10, .lines = &.{4} }, .{ .key = 20, .lines = &.{ 1, 4 } }, .{ .key = 30, .lines = &.{3} }, .{ .key = 40, .lines = &.{6} } };
    const removed: []const F.Entry = &.{ .{ .key = 10, .lines = &.{4} }, .{ .key = 30, .lines = &.{3} } };
    const long: []const F.Entry = &.{
        .{ .key = 1, .lines = &.{2} }, .{ .key = 2, .lines = &.{2} }, .{ .key = 3, .lines = &.{2} }, .{ .key = 4, .lines = &.{2} }, .{ .key = 5, .lines = &.{2} },
        .{ .key = 6, .lines = &.{2} }, .{ .key = 7, .lines = &.{2} }, .{ .key = 8, .lines = &.{2} }, .{ .key = 9, .lines = &.{2} }, .{ .key = 10, .lines = &.{2} },
    };
    const folded: []const F.Entry = &.{
        .{ .key = 1, .lines = &.{} }, .{ .key = 2, .lines = &.{3} }, .{ .key = 3, .lines = &.{1} }, .{ .key = 4, .lines = &.{3} }, .{ .key = 5, .lines = &.{} },
    };
    const all: F.Edges = .{ .start = true, .end = true };
    const neither: F.Edges = .{ .start = false, .end = false };
    const Case = struct {
        name: []const u8,
        entries: []const F.Entry = base,
        anchor: F.Anchor = .end,
        height: u32 = 4,
        edges: F.Edges = all,
        move: i32 = 0,
        limit: usize = std.math.maxInt(usize),
        key: ?i32,
        line: u32 = 0,
        row: u32 = 0,
        pad: u32 = 0,
        following: bool = true,
        need: F.Need = .none,
        bank: i64 = 0,
        drops: F.Trim = .{},
    };
    const cases = [_]Case{
        .{ .name = "empty", .entries = &.{}, .key = null, .pad = 4 },
        .{ .name = "empty missing both edges", .entries = &.{}, .edges = neither, .key = null, .pad = 4, .need = .{ .viewport = .above } },
        .{ .name = "empty missing newest", .entries = &.{}, .edges = .{ .start = true, .end = false }, .key = null, .pad = 4, .need = .{ .viewport = .below } },
        .{ .name = "empty keeps keyed anchor", .entries = &.{}, .anchor = middle, .move = 50, .key = null, .pad = 4, .following = false },
        .{ .name = "short bottom alignment", .height = 10, .key = 20, .pad = 2 },
        .{ .name = "short following feed needs older rows", .height = 10, .edges = neither, .key = 20, .pad = 2, .need = .{ .viewport = .above } },
        .{ .name = "pin needs newer rows before older margin", .anchor = .{ .at = .{ .key = 20 } }, .height = 10, .edges = neither, .key = 20, .following = false, .need = .{ .viewport = .below } },
        .{ .name = "short page at the true end needs older rows now", .anchor = middle, .height = 10, .edges = .{ .start = false, .end = true }, .key = 20, .pad = 2, .following = false, .need = .{ .viewport = .above } },
        .{ .name = "unknown end keeps a pin while newer rows load", .anchor = .{ .at = .{ .key = 30 } }, .edges = neither, .key = 30, .following = false, .need = .{ .viewport = .below } },
        .{ .name = "banked up before pinned gap", .entries = base, .height = 10, .edges = neither, .move = -3, .key = 20, .following = false, .bank = -3, .need = .{ .viewport = .above } },
        .{ .name = "exact screen", .height = 8, .key = 20 },
        .{ .name = "following before append", .key = 20, .line = 1, .row = 3 },
        .{ .name = "following after append", .entries = appended, .key = 40, .row = 2 },
        .{ .name = "anchored mid line", .anchor = middle, .key = 20, .line = 1, .row = 1, .following = false },
        .{ .name = "prepend preserves key line row", .entries = prepended, .anchor = middle, .key = 20, .line = 1, .row = 1, .following = false },
        .{ .name = "append preserves key line row", .entries = appended, .anchor = middle, .key = 20, .line = 1, .row = 1, .following = false },
        .{ .name = "both edits preserve key line row", .entries = both, .anchor = middle, .key = 20, .line = 1, .row = 1, .following = false },
        .{ .name = "up leaves follow", .move = -1, .key = 20, .line = 1, .row = 2, .following = false },
        .{ .name = "down resumes follow", .anchor = middle, .move = 2, .key = 20, .line = 1, .row = 3 },
        .{ .name = "exact unknown newest does not follow or bank", .anchor = middle, .move = 2, .edges = .{ .start = true, .end = false }, .key = 20, .line = 1, .row = 3, .following = false, .need = .{ .margin = .below } },
        .{ .name = "unknown newest stops without following", .anchor = middle, .move = 100, .edges = .{ .start = true, .end = false }, .key = 20, .line = 1, .row = 3, .following = false, .need = .{ .viewport = .below }, .bank = 16 },
        .{ .name = "unknown oldest banks above", .move = -100, .edges = .{ .start = false, .end = true }, .key = 20, .following = false, .need = .{ .viewport = .above }, .bank = -16 },
        .{ .name = "known oldest just stops", .move = -100, .key = 20, .following = false },
        .{ .name = "maximum up page", .move = std.math.minInt(i32), .key = 20, .following = false },
        .{ .name = "maximum down page", .anchor = middle, .move = std.math.maxInt(i32), .key = 20, .line = 1, .row = 3 },
        .{ .name = "both short nearer top", .anchor = .{ .at = .{ .key = 20, .line = 1 } }, .edges = neither, .key = 20, .line = 1, .following = false, .need = .{ .margin = .above } },
        .{ .name = "both short nearer bottom", .anchor = .{ .at = .{ .key = 20, .line = 1, .row = 2 } }, .edges = neither, .key = 20, .line = 1, .row = 2, .following = false, .need = .{ .margin = .below } },
        .{ .name = "both short tie", .anchor = middle, .edges = neither, .key = 20, .line = 1, .row = 1, .following = false, .need = .{ .margin = .above } },
        .{ .name = "less than one screen requests older", .entries = long, .height = 3, .anchor = .{ .at = .{ .key = 2 } }, .edges = .{ .start = false, .end = true }, .key = 2, .following = false, .need = .{ .margin = .above } },
        .{ .name = "one screen is enough margin", .entries = long, .height = 2, .anchor = .{ .at = .{ .key = 2 } }, .edges = neither, .key = 2, .following = false },
        .{ .name = "below one screen requests newer", .entries = long, .height = 5, .anchor = .{ .at = .{ .key = 8 } }, .edges = .{ .start = true, .end = false }, .key = 8, .following = false, .need = .{ .margin = .below } },
        .{ .name = "trim keeps hidden entries at both viewport edges", .entries = folded, .height = 7, .limit = 0, .key = 2 },
        .{ .name = "trim keeps hidden entries at both margin edges", .entries = folded, .height = 3, .anchor = .{ .at = .{ .key = 3 } }, .limit = 0, .key = 3, .following = false },
        .{ .name = "trim releases hidden entries beyond the upper margin", .entries = folded, .height = 1, .limit = 0, .key = 4, .row = 2, .drops = .{ .drop_front = 3 } },
        .{ .name = "trim releases hidden entries beyond the lower margin", .entries = folded, .height = 1, .anchor = .{ .at = .{ .key = 2 } }, .limit = 0, .key = 2, .following = false, .drops = .{ .drop_back = 3 } },
        .{ .name = "at the loaded top prefetch keeps the opposite margin", .entries = folded, .edges = neither, .height = 4, .move = -3, .limit = 0, .key = 2, .following = false, .need = .{ .margin = .above } },
        .{ .name = "scroll past the top frees the lower margin but keeps the visible group", .entries = folded, .edges = neither, .height = 3, .move = -5, .limit = 0, .key = 2, .following = false, .need = .{ .viewport = .above }, .bank = -1, .drops = .{ .drop_back = 3 } },
        .{ .name = "scroll past the bottom frees the upper margin but keeps the visible group", .entries = folded, .edges = neither, .height = 3, .move = 1, .limit = 0, .key = 4, .following = false, .need = .{ .viewport = .below }, .bank = 1, .drops = .{ .drop_front = 3 } },
        .{ .name = "a banked scroll keeps partially visible entries", .entries = base, .edges = neither, .height = 6, .move = -3, .limit = 0, .key = 20, .following = false, .need = .{ .viewport = .above }, .bank = -1 },
        .{ .name = "trim far back", .entries = long, .height = 2, .anchor = .{ .at = .{ .key = 2 } }, .limit = 6, .key = 2, .following = false, .drops = .{ .drop_back = 4 } },
        .{ .name = "trim far front", .entries = long, .height = 2, .anchor = .{ .at = .{ .key = 9 } }, .limit = 6, .key = 9, .following = false, .drops = .{ .drop_front = 4 } },
        .{ .name = "trim follows newest", .entries = long, .height = 2, .limit = 6, .key = 10, .drops = .{ .drop_front = 4 } },
        .{ .name = "trim protects loading margins over bound", .entries = long, .height = 2, .anchor = .{ .at = .{ .key = 5 } }, .limit = 0, .key = 5, .following = false, .drops = .{ .drop_front = 3, .drop_back = 4 } },
        .{ .name = "trim keeps partial entries", .entries = both, .anchor = middle, .height = 1, .limit = 0, .key = 20, .line = 1, .row = 1, .following = false, .drops = .{ .drop_front = 1, .drop_back = 2 } },
        .{ .name = "missing key uses successor", .height = 2, .entries = removed, .anchor = middle, .key = 30, .row = 1, .following = false },
        .{ .name = "missing key near the end backfills before its successor", .entries = removed, .anchor = middle, .key = 10, .row = 3, .following = false },
        .{ .name = "missing before first", .anchor = .{ .at = .{ .key = 10, .row = 1 } }, .key = 20, .following = false },
        .{ .name = "missing after last", .height = 1, .anchor = .{ .at = .{ .key = 40, .line = 10, .row = 10 } }, .key = 30, .row = 2, .following = false },
        .{ .name = "missing after last backfills the final screen", .anchor = .{ .at = .{ .key = 40, .line = 10, .row = 10 } }, .key = 20, .line = 1, .row = 3, .following = false },
        .{ .name = "taller view keeps the short chat bottom aligned", .anchor = middle, .height = 20, .key = 20, .pad = 12, .following = false },
        .{ .name = "trim keeps the margin above the backfilled viewport", .entries = long, .anchor = .{ .at = .{ .key = 10 } }, .height = 4, .limit = 0, .key = 9, .following = false, .drops = .{ .drop_front = 6 } },
        .{ .name = "zero height is inert", .anchor = middle, .height = 0, .move = 50, .edges = neither, .limit = 0, .key = null, .following = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("Feed case: {s}\n", .{case.name});
        var feed: F = .{ .anchor = case.anchor };
        feed.scroll(case.entries, case.height, case.move, case.edges);
        const anchor = feed.anchor;
        const view = feed.visible(case.entries, case.height, case.edges);
        const key = if (view.first < case.entries.len) case.entries[view.first].key else null;
        try std.testing.expectEqual(case.key, key);
        try std.testing.expectEqual(case.line, view.line);
        try std.testing.expectEqual(case.row, view.row);
        try std.testing.expectEqual(case.pad, view.pad);
        try std.testing.expectEqual(case.following, feed.following());
        try std.testing.expectEqual(case.bank, feed.banked_rows);
        try std.testing.expectEqualDeep(case.need, feed.need(case.entries, case.height, case.edges));
        const drops = feed.trim(case.entries, case.height, case.limit, case.edges);
        try std.testing.expectEqualDeep(case.drops, drops);
        const retained = case.entries[drops.drop_front .. case.entries.len - drops.drop_back];
        const after = feed.visible(retained, case.height, case.edges);
        const after_key = if (after.first < retained.len) retained[after.first].key else null;
        try std.testing.expectEqual(case.key, after_key);
        try std.testing.expectEqual(view.line, after.line);
        try std.testing.expectEqual(view.row, after.row);
        try std.testing.expectEqual(view.pad, after.pad);
        try std.testing.expectEqualDeep(anchor, feed.anchor);
        try std.testing.expectEqual(case.bank, feed.banked_rows);
    }
}

test "Feed resize preserves logical line within a long entry; replace clamps each anchor" {
    const F = Feed(u64);
    const all: F.Edges = .{ .start = true, .end = true };
    const wide: F.Entry = .{ .key = 20, .lines = &.{ 2, 3, 4, 2 } };
    const narrow: F.Entry = .{ .key = 20, .lines = &.{ 20, 30, 40, 20 } };
    const shorter: F.Entry = .{ .key = 20, .lines = &.{ 1, 1, 2 } };
    const tiny: F.Entry = .{ .key = 20, .lines = &.{1} };
    const anchored: F.Anchor = .{ .at = .{ .key = 20, .line = 2, .row = 3 } };
    var feed: F = .{ .anchor = anchored };
    try std.testing.expectEqualDeep(F.Visible{ .first = 0, .line = 2, .row = 2 }, feed.visible(&.{wide}, 4, all));
    try std.testing.expectEqualDeep(F.Visible{ .first = 0, .line = 2, .row = 3 }, feed.visible(&.{narrow}, 8, all));
    try std.testing.expectEqualDeep(F.Visible{ .first = 0 }, feed.visible(&.{shorter}, 4, all));
    try std.testing.expectEqualDeep(F.Visible{ .first = 0, .pad = 3 }, feed.visible(&.{tiny}, 4, all));
    try std.testing.expectEqualDeep(anchored, feed.anchor);

    const Case = struct { anchor: F.Anchor, replacement: F.Entry, expected: F.Anchor };
    const other: F.Anchor = .{ .at = .{ .key = 10, .line = 3, .row = 7 } };
    const cases = [_]Case{
        .{ .anchor = .end, .replacement = tiny, .expected = .end },
        .{ .anchor = other, .replacement = tiny, .expected = other },
        .{ .anchor = anchored, .replacement = narrow, .expected = anchored },
        .{ .anchor = anchored, .replacement = shorter, .expected = .{ .at = .{ .key = 20, .line = 2, .row = 1 } } },
        .{ .anchor = anchored, .replacement = tiny, .expected = .{ .at = .{ .key = 20 } } },
    };
    for (cases) |case| {
        feed = .{ .anchor = case.anchor, .banked_rows = -3 };
        feed.replace(case.replacement);
        try std.testing.expectEqualDeep(case.expected, feed.anchor);
        try std.testing.expectEqual(@as(i64, -3), feed.banked_rows);
    }
    feed.follow();
    try std.testing.expect(feed.following());
    try std.testing.expectEqual(@as(i64, 0), feed.banked_rows);
    try std.testing.expectEqualDeep(F.Visible{ .first = 0, .line = 3, .row = 12 }, feed.visible(&.{narrow}, 8, all));
}

test "SUI-203 Feed anchor apply: follow clears the pin and banked rows, a pin keeps them" {
    const F = Feed(u64);
    const Case = struct { name: []const u8, start: F.Anchor, event: F.Event, expected: F.Anchor, following: bool, banked: i64 };
    const pinned: F.Anchor = .{ .at = .{ .key = 20, .line = 1, .row = 2 } };
    const pin: F.Event = .{ .pin = .{ .key = 30, .line = 2, .row = 1 } };
    const pinned_to: F.Anchor = .{ .at = .{ .key = 30, .line = 2, .row = 1 } };
    const cases = [_]Case{
        .{ .name = "follow from end", .start = .end, .event = .follow, .expected = .end, .following = true, .banked = 0 },
        .{ .name = "follow from pin", .start = pinned, .event = .follow, .expected = .end, .following = true, .banked = 0 },
        .{ .name = "pin from end", .start = .end, .event = pin, .expected = pinned_to, .following = false, .banked = -5 },
        .{ .name = "pin replaces pin", .start = pinned, .event = pin, .expected = pinned_to, .following = false, .banked = -5 },
    };
    for (cases) |case| {
        errdefer std.debug.print("case={s}\n", .{case.name});
        var feed: F = .{ .anchor = case.start, .banked_rows = -5 };
        feed.apply(case.event);
        try std.testing.expectEqualDeep(case.expected, feed.anchor);
        try std.testing.expectEqual(case.following, feed.following());
        try std.testing.expectEqual(case.banked, feed.banked_rows);
    }
    var feed: F = .{ .anchor = pinned, .banked_rows = 7 };
    feed.follow();
    try std.testing.expectEqual(@as(i64, 0), feed.banked_rows);
    try std.testing.expect(feed.following());
}

test "Feed banks bounded overscroll, spends loaded rows, and clears reversal and true edges" {
    const F = Feed(u64);
    const entries: []const F.Entry = &.{ .{ .key = 10, .lines = &.{3} }, .{ .key = 20, .lines = &.{5} }, .{ .key = 30, .lines = &.{5} }, .{ .key = 40, .lines = &.{10} } };
    const unknown: F.Edges = .{ .start = false, .end = false };
    const known: F.Edges = .{ .start = true, .end = true };
    var feed: F = .{};
    feed.scroll(entries[2..3], 4, -7, unknown);
    try std.testing.expectEqualDeep(F.Anchor{ .at = .{ .key = 30 } }, feed.anchor);
    try std.testing.expectEqual(@as(i64, -6), feed.banked_rows);
    feed.append(entries[2..], 4, unknown);
    try std.testing.expectEqual(@as(i64, -6), feed.banked_rows);
    feed.prepend(entries[1..3], 4, unknown);
    try std.testing.expectEqualDeep(F.Anchor{ .at = .{ .key = 20 } }, feed.anchor);
    try std.testing.expectEqual(@as(i64, -1), feed.banked_rows);
    feed.prepend(entries[0..3], 4, unknown);
    try std.testing.expectEqualDeep(F.Anchor{ .at = .{ .key = 10, .row = 2 } }, feed.anchor);
    try std.testing.expectEqual(@as(i64, 0), feed.banked_rows);

    feed.scroll(entries, 4, std.math.minInt(i32), unknown);
    feed.scroll(entries, 4, -100, unknown);
    try std.testing.expectEqual(@as(i64, -16), feed.banked_rows);
    feed.scroll(entries, 4, 2, unknown);
    try std.testing.expectEqual(@as(i64, 0), feed.banked_rows);
    try std.testing.expectEqualDeep(F.Anchor{ .at = .{ .key = 10, .row = 2 } }, feed.anchor);
    feed.scroll(entries, 4, -100, unknown);
    feed.prepend(entries, 4, known);
    try std.testing.expectEqual(@as(i64, 0), feed.banked_rows);
    try std.testing.expect(!feed.following());

    feed = .{};
    feed.scroll(entries[0..2], 4, 7, unknown);
    try std.testing.expect(!feed.following());
    try std.testing.expectEqual(@as(i64, 7), feed.banked_rows);
    feed.append(entries[0..3], 4, unknown);
    try std.testing.expectEqualDeep(F.Anchor{ .at = .{ .key = 30, .row = 1 } }, feed.anchor);
    try std.testing.expectEqual(@as(i64, 2), feed.banked_rows);
    feed.append(entries, 4, known);
    try std.testing.expectEqualDeep(F.Anchor{ .at = .{ .key = 30, .row = 3 } }, feed.anchor);
    try std.testing.expectEqual(@as(i64, 0), feed.banked_rows);
    feed.scroll(entries, 4, 100, unknown);
    try std.testing.expectEqual(@as(i64, 16), feed.banked_rows);
    feed.append(entries, 4, known);
    try std.testing.expect(feed.following());
    try std.testing.expectEqual(@as(i64, 0), feed.banked_rows);

    feed.scroll(entries, 4, 100, unknown);
    feed.scroll(entries, 4, -2, unknown);
    try std.testing.expectEqual(@as(i64, 0), feed.banked_rows);
    try std.testing.expectEqualDeep(F.Anchor{ .at = .{ .key = 40, .row = 4 } }, feed.anchor);

    feed = .{};
    feed.scroll(&.{}, 4, -7, unknown);
    try std.testing.expectEqual(@as(i64, -7), feed.banked_rows);
    feed.prepend(entries, 4, unknown);
    try std.testing.expectEqualDeep(F.Anchor{ .at = .{ .key = 30, .row = 4 } }, feed.anchor);
    try std.testing.expectEqual(@as(i64, 0), feed.banked_rows);

    feed = .{ .anchor = .{ .at = .{ .key = 20, .row = 2 } } };
    const anchor = feed.anchor;
    feed.prepend(entries, 4, known);
    feed.append(entries, 4, known);
    try std.testing.expectEqualDeep(anchor, feed.anchor);
    feed.follow();
    feed.append(entries, 4, known);
    try std.testing.expectEqualDeep(F.Visible{ .first = 3, .row = 6 }, feed.visible(entries, 4, known));
}

test "Feed supports ordered compound keys and wide row totals" {
    const Key = struct {
        position: u64,
        ordinal: u32,
        pub fn order(a: @This(), b: @This()) std.math.Order {
            const primary = std.math.order(a.position, b.position);
            return if (primary == .eq) std.math.order(a.ordinal, b.ordinal) else primary;
        }
    };
    const F = Feed(Key);
    const all: F.Edges = .{ .start = true, .end = true };
    const entries: []const F.Entry = &.{
        .{ .key = .{ .position = 10, .ordinal = 0 }, .lines = &.{std.math.maxInt(u32)} },
        .{ .key = .{ .position = 10, .ordinal = 2 }, .lines = &.{ std.math.maxInt(u32), 10 } },
        .{ .key = .{ .position = 11, .ordinal = 0 }, .lines = &.{10} },
    };
    var feed: F = .{ .anchor = .{ .at = .{ .key = .{ .position = 10, .ordinal = 1 }, .row = 7 } } };
    try std.testing.expectEqualDeep(F.Visible{ .first = 1, .row = 7 }, feed.visible(entries, 4, all));
    feed.follow();
    try std.testing.expectEqualDeep(F.Visible{ .first = 2, .row = 6 }, feed.visible(entries, 4, all));
    feed.scroll(entries, 4, -30, .{ .start = false, .end = true });
    try std.testing.expectEqualDeep(F.Visible{ .first = 1, .row = std.math.maxInt(u32) - 14 }, feed.visible(entries, 4, all));
}

test "Feed hidden keyed entries have no height and never become scroll anchors" {
    const F = Feed(u64);
    const all: F.Edges = .{ .start = true, .end = true };
    const entries: []const F.Entry = &.{ .{ .key = 1, .lines = &.{} }, .{ .key = 2, .lines = &.{4} }, .{ .key = 3, .lines = &.{} } };
    var view: F = .{};
    try std.testing.expectEqual(@as(usize, 1), view.visible(entries, 2, all).first);
    view.scroll(entries, 2, -1, .{ .start = false, .end = true });
    try std.testing.expectEqual(@as(u64, 2), view.anchor.at.key);
    view.scroll(entries[0..1], 2, -8, .{ .start = false, .end = false });
    try std.testing.expectEqual(@as(i64, -8), view.banked_rows);
    try std.testing.expectEqual(@as(usize, 1), view.visible(entries[0..1], 2, .{ .start = false, .end = false }).first);
}

test "Feed show scrolls the least that brings an entry into full view" {
    const F = Feed(i32);
    const entries: []const F.Entry = &.{
        .{ .key = 1, .lines = &.{2} }, .{ .key = 2, .lines = &.{2} }, .{ .key = 3, .lines = &.{2} }, .{ .key = 4, .lines = &.{2} },      .{ .key = 5, .lines = &.{2} },
        .{ .key = 6, .lines = &.{2} }, .{ .key = 7, .lines = &.{2} }, .{ .key = 8, .lines = &.{2} }, .{ .key = 9, .lines = &.{ 3, 3 } }, .{ .key = 10, .lines = &.{2} },
    };
    const all: F.Edges = .{ .start = true, .end = true };
    const Case = struct { name: []const u8, anchor: F.Anchor, key: i32, at_line: ?u32 = null, first: usize, line: u32 = 0, row: u32 = 0, follows: bool = false };
    for ([_]Case{
        .{ .name = "an entry in full view stays put", .anchor = .{ .at = .{ .key = 3 } }, .key = 4, .first = 2 },
        .{ .name = "an entry above comes in at the top", .anchor = .{ .at = .{ .key = 5 } }, .key = 2, .first = 1 },
        .{ .name = "an entry cut at the top comes in whole", .anchor = .{ .at = .{ .key = 3, .row = 1 } }, .key = 3, .first = 2 },
        .{ .name = "an entry below comes in at the bottom", .anchor = .{ .at = .{ .key = 1 } }, .key = 5, .first = 3 },
        .{ .name = "an entry taller than the view shows from its top", .anchor = .{ .at = .{ .key = 1 } }, .key = 9, .first = 8 },
        .{ .name = "the newest entry below follows the end again", .anchor = .{ .at = .{ .key = 1 } }, .key = 10, .first = 8, .line = 1, .row = 1, .follows = true },
        .{ .name = "a key no longer held leaves the view alone", .anchor = .{ .at = .{ .key = 3 } }, .key = 42, .first = 2 },
        .{ .name = "a line of an entry taller than the view comes in, not the entry's top", .anchor = .{ .at = .{ .key = 1 } }, .key = 9, .at_line = 1, .first = 8, .row = 2 },
        .{ .name = "a line in view of an entry taller than the view stays put", .anchor = .{ .at = .{ .key = 9, .row = 2 } }, .key = 9, .at_line = 1, .first = 8, .row = 2 },
        .{ .name = "a line of an entry that fits shows the whole entry", .anchor = .{ .at = .{ .key = 1 } }, .key = 5, .at_line = 0, .first = 3 },
    }) |case| {
        var feed: F = .{ .anchor = case.anchor };
        feed.show(entries, 4, case.key, .{ .reveal = case.at_line }, all);
        const visible = feed.visible(entries, 4, all);
        std.testing.expectEqual(case.first, visible.first) catch |err| {
            std.debug.print("case: {s}\n", .{case.name});
            return err;
        };
        try std.testing.expectEqual(case.line, visible.line);
        try std.testing.expectEqual(case.row, visible.row);
        try std.testing.expectEqual(case.follows, feed.following());
    }
}

test "Feed pin uses the nearest full viewport at a known end" {
    const F = Feed(u64);
    const entries: []const F.Entry = &.{ .{ .key = 1, .lines = &.{ 2, 4 } }, .{ .key = 2, .lines = &.{} }, .{ .key = 3, .lines = &.{2} } };
    const all: F.Edges = .{ .start = true, .end = true };
    const pin: F.Anchor = .{ .at = .{ .key = 3 } };
    var feed: F = .{ .anchor = pin };
    try std.testing.expectEqualDeep(F.Visible{ .first = 0, .line = 1, .row = 2 }, feed.visible(entries, 4, all));
    feed.show(entries, 4, 3, .{ .reveal = null }, all);
    try std.testing.expectEqualDeep(pin, feed.anchor);
    var down = feed;
    down.scroll(entries, 4, 1, all);
    try std.testing.expect(down.following());
    try std.testing.expectEqualDeep(feed.visible(entries, 4, all), down.visible(entries, 4, all));
    feed.scroll(entries, 4, -1, all);
    try std.testing.expectEqualDeep(F.Visible{ .first = 0, .line = 1, .row = 1 }, feed.visible(entries, 4, all));
    feed.scroll(entries, 4, 1, all);
    try std.testing.expect(feed.following());
}

test "Feed fills below a pin until the end, then above it, without following later output" {
    const F = Feed(u64);
    const entries: []const F.Entry = &.{ .{ .key = 1, .lines = &.{8} }, .{ .key = 2, .lines = &.{1} }, .{ .key = 3, .lines = &.{1} }, .{ .key = 4, .lines = &.{8} } };
    const open: F.Edges = .{ .start = false, .end = false };
    const end: F.Edges = .{ .start = false, .end = true };
    var feed: F = .{ .anchor = .{ .at = .{ .key = 2 } } };
    try std.testing.expectEqualDeep(F.Need{ .viewport = .below }, feed.need(entries[1..2], 5, open));
    feed.append(entries[1..3], 5, end);
    try std.testing.expectEqualDeep(F.Need{ .viewport = .above }, feed.need(entries[1..3], 5, end));
    feed.prepend(entries[0..3], 5, end);
    try std.testing.expectEqualDeep(F.Visible{ .first = 0, .row = 5 }, feed.visible(entries[0..3], 5, end));
    feed.append(entries, 5, end);
    try std.testing.expectEqualDeep(F.Visible{ .first = 1 }, feed.visible(entries, 5, end));
    try std.testing.expect(!feed.following());
}

test "Feed selecting an earlier row keeps it in view as it expands or newer rows arrive" {
    const F = Feed(u64);
    const edges: F.Edges = .{ .start = true, .end = true };
    var entries = [_]F.Entry{ .{ .key = 1, .lines = &.{8} }, .{ .key = 2, .lines = &.{1} }, .{ .key = 3, .lines = &.{1} }, .{ .key = 4, .lines = &.{9} } };
    var feed: F = .{ .anchor = .{ .at = .{ .key = 3 } } };
    const before = feed.visible(entries[0..3], 4, edges);
    feed.show(entries[0..3], 4, 2, .{ .reveal = null }, edges);
    try std.testing.expectEqualDeep(before, feed.visible(entries[0..3], 4, edges));
    entries[1].lines = &.{ 1, 7 };
    feed.replace(entries[1]);
    try std.testing.expectEqualDeep(F.Visible{ .first = 1 }, feed.visible(entries[0..3], 4, edges));
    feed.append(&entries, 4, edges);
    try std.testing.expectEqualDeep(F.Visible{ .first = 1 }, feed.visible(&entries, 4, edges));
}

test "Feed selecting an earlier part of the same entry keeps that part visible after reflow" {
    const F = Feed(u64);
    const all: F.Edges = .{ .start = true, .end = true };
    const tool: F.Entry = .{ .key = 1, .lines = &.{ 5, 1, 1, 2 } };
    var feed: F = .{ .anchor = .{ .at = .{ .key = 1, .line = 2 } } };
    try std.testing.expectEqualDeep(F.Visible{ .first = 0, .line = 2 }, feed.visible(&.{tool}, 3, all));
    const taller = feed.visible(&.{tool}, 5, all);
    feed.show(&.{tool}, 5, 1, .{ .reveal = 1 }, all);
    try std.testing.expectEqualDeep(taller, feed.visible(&.{tool}, 5, all));
    const expanded: F.Entry = .{ .key = 1, .lines = &.{ 5, 8, 1, 2 } };
    feed.replace(expanded);
    try std.testing.expectEqualDeep(F.Visible{ .first = 0, .line = 1 }, feed.visible(&.{expanded}, 5, all));
}

test "Feed clicks retain the clipped row and skip hidden entries without taking over follow" {
    const F = Feed(u64);
    const all: F.Edges = .{ .start = true, .end = true };
    const entries: []const F.Entry = &.{ .{ .key = 1, .lines = &.{ 2, 5 } }, .{ .key = 2, .lines = &.{} }, .{ .key = 3, .lines = &.{1} }, .{ .key = 4, .lines = &.{8} } };
    const first: F.Visible = .{ .first = 0, .line = 1, .row = 2 };
    for ([_]bool{ false, true }) |follow| {
        var feed: F = .{};
        if (!follow) feed.apply(.{ .pin = .{ .key = 3 } });
        try std.testing.expectEqualDeep(first, feed.visible(entries[0..3], 4, all));
        for ([_]F.Selection{ .{ .reveal = null }, .{ .click = first } }) |selection| {
            feed.show(entries[0..3], 4, 2, selection, all);
            try std.testing.expectEqualDeep(first, feed.visible(entries[0..3], 4, all));
        }
        feed.show(entries[0..3], 4, 1, .{ .click = first }, all);
        try std.testing.expectEqualDeep(first, feed.visible(entries[0..3], 4, all));
        feed.append(entries, 4, all);
        try std.testing.expectEqual(follow, feed.following());
        try std.testing.expectEqualDeep(if (follow) F.Visible{ .first = 3, .row = 4 } else first, feed.visible(entries, 4, all));
    }
}
