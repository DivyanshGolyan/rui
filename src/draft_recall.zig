const std = @import("std");

pub const Recalled = struct { position: u64, end: u64 };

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
