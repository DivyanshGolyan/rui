const std = @import("std");
const protocol = @import("protocol.zig");
const content_value = @import("content_value.zig");
const capacity = @import("pending_command.zig").command_capacity;

pub const Recalled = struct { position: u64, end: u64 };

pub const Found = struct { at: Recalled, length: usize, slash: bool };

pub const Page = struct { end: ?u64, position: u64, direction: @FieldType(protocol.ActivityPage, "direction") };

pub fn page(from: ?Recalled, older: bool) Page {
    std.debug.assert(older or from != null);
    const shown = from orelse return .{ .end = null, .position = 0, .direction = .backward };
    return .{ .end = shown.end, .position = shown.position, .direction = if (older) .backward else .forward };
}

pub fn candidate(content: content_value.Available) ?content_value.Reference {
    const text = switch (content) {
        .value => |value| if (value == .text) value.text else return null,
        .unavailable => return null,
    };
    return if (text.length <= capacity) text else null;
}

pub const Staged = struct { length: u64, first: ?u8, refused: bool };

pub fn shows(at: Recalled, staged: Staged) ?Found {
    const slash = staged.first == '/';
    if (staged.refused or staged.length + @intFromBool(slash) > capacity) return null;
    return .{ .at = at, .length = @intCast(staged.length), .slash = slash };
}

pub const Recall = struct {
    shown: ?Recalled = null,
    pending: i32 = 0,
    reader: enum { idle, current, stale } = .idle,

    pub const Event = union(enum) {
        edited,
        paste_started,
        pressed: bool,
        poll,
        abandoned,
        landed: struct { older: bool, same_draft: bool, found: bool },
        shows: ?Recalled,
    };

    pub const Effect = union(enum) {
        none,
        queued,
        read: struct { from: ?Recalled, older: bool },
        stale,
        show,
        oldest,
        emptied,
    };

    pub fn browsing(self: *const Recall) bool {
        return self.shown != null or self.pending != 0 or self.reader == .current;
    }

    pub fn update(self: *Recall, event: Event) Effect {
        switch (event) {
            .edited, .paste_started => {
                if (event == .edited) self.shown = null;
                self.pending = 0;
                if (self.reader == .current) self.reader = .stale;
            },
            .pressed => |older| {
                self.pending += if (older) -1 else 1;
                return .queued;
            },
            .poll => {
                if (self.reader != .idle or self.pending == 0) return .none;
                const older = self.pending < 0;
                if (!older and self.shown == null) {
                    self.pending = 0;
                    return .none;
                }
                self.pending += if (older) 1 else -1;
                self.reader = .current;
                return .{ .read = .{ .from = self.shown, .older = older } };
            },
            .abandoned => {
                self.reader = .idle;
                self.pending = 0;
            },
            .landed => |answer| {
                const current = self.reader == .current;
                self.reader = .idle;
                if (!current or !answer.same_draft) return .stale;
                if (answer.found) return .show;
                if (!answer.older) return .emptied;
                self.pending = @max(self.pending, 0);
                return .oldest;
            },
            .shows => |shown| self.shown = shown,
        }
        return .none;
    }
};

test "a key owes one step in its direction" {
    for ([_]bool{ false, true }) |older| {
        var recall: Recall = .{};
        try std.testing.expectEqual(Recall.Effect.queued, recall.update(.{ .pressed = older }));
        try std.testing.expectEqual(@as(i32, if (older) -1 else 1), recall.pending);
    }
}

test "a poll reads one owed step at a time, and a newer step with nothing shown is dropped" {
    const at: Recalled = .{ .position = 3, .end = 9 };
    const Reader = @FieldType(Recall, "reader");
    for ([_]?Recalled{ null, at }) |shown| for ([_]i32{ -2, -1, 0, 1, 2 }) |pending| for (std.enums.values(Reader)) |reader| {
        errdefer std.debug.print("shown={} pending={} reader={s}\n", .{ shown != null, pending, @tagName(reader) });
        var recall: Recall = .{ .shown = shown, .pending = pending, .reader = reader };
        const effect = recall.update(.poll);
        if (reader != .idle or pending == 0) {
            try std.testing.expectEqual(Recall.Effect.none, effect);
            try std.testing.expectEqual(Recall{ .shown = shown, .pending = pending, .reader = reader }, recall);
        } else if (pending > 0 and shown == null) {
            try std.testing.expectEqual(Recall.Effect.none, effect);
            try std.testing.expectEqual(Recall{ .shown = null, .pending = 0, .reader = .idle }, recall);
        } else {
            try std.testing.expectEqual(Recall.Effect{ .read = .{ .from = shown, .older = pending < 0 } }, effect);
            try std.testing.expectEqual(Recall{ .shown = shown, .pending = pending + @as(i32, if (pending < 0) 1 else -1), .reader = .current }, recall);
        }
    };
}

test "an answer lands only on the draft its read began from: it shows, stops at the oldest, or empties past the newest" {
    const Reader = @FieldType(Recall, "reader");
    for (std.enums.values(Reader)) |reader| for ([_]i32{ -1, 0, 1 }) |pending| for ([_]bool{ false, true }) |older| for ([_]bool{ false, true }) |same_draft| for ([_]bool{ false, true }) |found| {
        errdefer std.debug.print("reader={s} pending={} older={} same_draft={} found={}\n", .{ @tagName(reader), pending, older, same_draft, found });
        var recall: Recall = .{ .pending = pending, .reader = reader };
        const effect = recall.update(.{ .landed = .{ .older = older, .same_draft = same_draft, .found = found } });
        const want: Recall.Effect = if (reader != .current or !same_draft) .stale else if (found) .show else if (!older) .emptied else .oldest;
        try std.testing.expectEqual(want, effect);
        try std.testing.expectEqual(Reader.idle, recall.reader);
        try std.testing.expectEqual(if (want == .oldest) @max(pending, 0) else pending, recall.pending);
    };
}

test "an edit forgets the shown message, a paste keeps it, and both drop owed steps and stale a running read" {
    const at: Recalled = .{ .position = 3, .end = 9 };
    const Reader = @FieldType(Recall, "reader");
    for ([_]Recall.Event{ .edited, .paste_started, .abandoned }) |event| for (std.enums.values(Reader)) |reader| {
        var recall: Recall = .{ .shown = at, .pending = -2, .reader = reader };
        try std.testing.expectEqual(Recall.Effect.none, recall.update(event));
        try std.testing.expectEqual(@as(i32, 0), recall.pending);
        try std.testing.expectEqual(if (event == .edited) null else @as(?Recalled, at), recall.shown);
        try std.testing.expectEqual(switch (event) {
            .abandoned => Reader.idle,
            else => if (reader == .current) Reader.stale else reader,
        }, recall.reader);
    };
    var recall: Recall = .{};
    try std.testing.expectEqual(Recall.Effect.none, recall.update(.{ .shows = at }));
    try std.testing.expectEqual(@as(?Recalled, at), recall.shown);
}

test "browsing is a shown message, an owed step, or a read in flight, and nothing else" {
    const at: Recalled = .{ .position = 3, .end = 9 };
    const Reader = @FieldType(Recall, "reader");
    for ([_]?Recalled{ null, at }) |shown| for ([_]i32{ -1, 0, 1 }) |pending| for (std.enums.values(Reader)) |reader| {
        errdefer std.debug.print("shown={} pending={} reader={s}\n", .{ shown != null, pending, @tagName(reader) });
        const recall: Recall = .{ .shown = shown, .pending = pending, .reader = reader };
        try std.testing.expectEqual(shown != null or pending != 0 or reader == .current, recall.browsing());
    };
}

test "a recall step reads one admission back from the shown message, or from the newest when nothing is shown" {
    const at: Recalled = .{ .position = 3, .end = 9 };
    const Case = struct { from: ?Recalled, older: bool, want: Page };
    const cases = [_]Case{
        .{ .from = null, .older = true, .want = .{ .end = null, .position = 0, .direction = .backward } },
        .{ .from = at, .older = true, .want = .{ .end = 9, .position = 3, .direction = .backward } },
        .{ .from = at, .older = false, .want = .{ .end = 9, .position = 3, .direction = .forward } },
    };
    for (cases) |case| try std.testing.expectEqual(case.want, page(case.from, case.older));
}

test "only a text admission that fits the draft is a recall candidate" {
    const fits: content_value.Reference = .{ .length = capacity, .digest = @splat(1) };
    const over: content_value.Reference = .{ .length = capacity + 1, .digest = @splat(2) };
    const empty: content_value.Reference = .{ .length = 0, .digest = @splat(3) };
    const Case = struct { content: content_value.Available, want: ?content_value.Reference };
    const cases = [_]Case{
        .{ .content = .{ .value = .{ .text = empty } }, .want = empty },
        .{ .content = .{ .value = .{ .text = fits } }, .want = fits },
        .{ .content = .{ .value = .{ .text = over } }, .want = null },
        .{ .content = .{ .value = .{ .parts = .{ .identity = empty, .owner = .{ .message = 1 } } } }, .want = null },
        .{ .content = .unavailable, .want = null },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        try std.testing.expectEqual(case.want, candidate(case.content));
    }
}

test "a staged recall shows when its text checks clean and fits the draft with a leading slash escaped" {
    const at: Recalled = .{ .position = 3, .end = 9 };
    const Case = struct { staged: Staged, want: ?Found };
    const cases = [_]Case{
        .{ .staged = .{ .length = 0, .first = null, .refused = false }, .want = .{ .at = at, .length = 0, .slash = false } },
        .{ .staged = .{ .length = 5, .first = 'h', .refused = false }, .want = .{ .at = at, .length = 5, .slash = false } },
        .{ .staged = .{ .length = 5, .first = '/', .refused = false }, .want = .{ .at = at, .length = 5, .slash = true } },
        .{ .staged = .{ .length = 5, .first = 'h', .refused = true }, .want = null },
        .{ .staged = .{ .length = 5, .first = '/', .refused = true }, .want = null },
        .{ .staged = .{ .length = capacity, .first = 'h', .refused = false }, .want = .{ .at = at, .length = capacity, .slash = false } },
        .{ .staged = .{ .length = capacity - 1, .first = '/', .refused = false }, .want = .{ .at = at, .length = capacity - 1, .slash = true } },
        .{ .staged = .{ .length = capacity, .first = '/', .refused = false }, .want = null },
        .{ .staged = .{ .length = capacity + 1, .first = 'h', .refused = false }, .want = null },
    };
    for (cases, 0..) |case, row| {
        errdefer std.debug.print("row {d}\n", .{row});
        try std.testing.expectEqual(case.want, shows(at, case.staged));
    }
}
