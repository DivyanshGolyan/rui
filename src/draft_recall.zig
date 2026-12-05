//! Up and Down through sent messages in the composer: which sent message the draft shows, how many
//! steps the keys still owe, and whether a read for one is running. Pure: no allocator, no I/O.
//! The shell reports keys, edits, reads and fills, reads the sent message a step asks for, and
//! clears the draft when a step past the newest empties it.

const std = @import("std");

/// Where a sent message lies in the transcript.
pub const Recalled = struct { position: u64, end: u64 };

pub const Recall = struct {
    /// The sent message the draft shows, until an edit makes the draft the person's own.
    shown: ?Recalled = null,
    /// Steps the keys still owe: below zero toward older messages, above toward newer.
    pending: i32 = 0,
    /// Whether a read for a step runs, and whether an edit since made its answer stale.
    reader: enum { idle, current, stale } = .idle,

    pub const Event = union(enum) {
        /// The draft changed by hand, so it no longer shows a sent message.
        edited,
        /// A paste began: owed steps drop and a running read goes stale, but the draft keeps what it shows.
        paste_started,
        /// Up (older) or Down was pressed. `typing` says the draft owns the key: a paste is running.
        /// `draft_empty` says the draft holds nothing of the person's own.
        pressed: struct { older: bool, typing: bool, draft_empty: bool },
        /// The shell may start one read now.
        poll,
        /// The read ended without an answer.
        abandoned,
        /// The read answered. `same_draft` says the draft has not changed since it began; `found`
        /// says a message lay in that direction.
        landed: struct { older: bool, same_draft: bool, found: bool },
        /// The draft now shows this sent message, or none: a fill or a restored snapshot.
        shows: ?Recalled,
    };

    pub const Effect = union(enum) {
        none,
        /// The key belongs to the draft, not to recall.
        typed,
        /// The key waits for its turn to read.
        queued,
        /// Read the next sent message from `from` (the newest when null) in this direction.
        read: struct { from: ?Recalled, older: bool },
        /// The answer is for a draft that has since changed; drop it.
        stale,
        /// Fill the draft with the message the read found.
        show,
        /// There is nothing older; the draft stays.
        oldest,
        /// Past the newest message: clear the draft.
        emptied,
    };

    pub fn update(self: *Recall, event: Event) Effect {
        switch (event) {
            .edited => {
                self.shown = null;
                self.invalidate();
            },
            .paste_started => self.invalidate(),
            .pressed => |key| {
                if (key.typing or (self.shown == null and !key.draft_empty)) return .typed;
                self.pending += if (key.older) -1 else 1;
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

    fn invalidate(self: *Recall) void {
        self.pending = 0;
        if (self.reader == .current) self.reader = .stale;
    }
};

test "a key steps through sent messages only while the draft is empty or shows one, and never while pasting" {
    const at: Recalled = .{ .position = 3, .end = 9 };
    for ([_]?Recalled{ null, at }) |shown| for ([_]bool{ false, true }) |older| for ([_]bool{ false, true }) |typing| for ([_]bool{ false, true }) |draft_empty| {
        errdefer std.debug.print("shown={} older={} typing={} draft_empty={}\n", .{ shown != null, older, typing, draft_empty });
        var recall: Recall = .{ .shown = shown };
        const typed = typing or (shown == null and !draft_empty);
        const want: Recall.Effect = if (typed) .typed else .queued;
        try std.testing.expectEqual(want, recall.update(.{ .pressed = .{ .older = older, .typing = typing, .draft_empty = draft_empty } }));
        try std.testing.expectEqual(@as(i32, if (typed) 0 else if (older) -1 else 1), recall.pending);
    };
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
