const std = @import("std");
const protocol = @import("../../protocol.zig");
const session_list = @import("../../session_list.zig");
const Store = @import("../Store.zig").Store;
const session_list_read = @import("../domain/session_list_read.zig");
const store_testing = @import("../testing.zig");
const configureTestSession = store_testing.configureTestSession;

const Callback = enum { head, row, archived_row, tail };

const Recorder = struct {
    fail: bool,
    calls: std.enums.EnumArray(Callback, usize) = .initFill(0),
    seen_row: ?*const session_list.Row = null,
    seen_archived: ?*const session_list.ArchivedRow = null,
    seen_tail: ?session_list.Tail = null,

    fn outcome(self: *Recorder, callback: Callback) error{VisitorRefused}!void {
        self.calls.set(callback, self.calls.get(callback) + 1);
        if (self.fail) return error.VisitorRefused;
    }

    pub fn head(self: *Recorder) !void {
        return self.outcome(.head);
    }

    pub fn row(self: *Recorder, values: *const session_list.Row) !void {
        self.seen_row = values;
        return self.outcome(.row);
    }

    pub fn archivedRow(self: *Recorder, values: *const session_list.ArchivedRow) !void {
        self.seen_archived = values;
        return self.outcome(.archived_row);
    }

    pub fn tail(self: *Recorder, values: session_list.Tail) !void {
        self.seen_tail = values;
        return self.outcome(.tail);
    }
};

const tail_argument: session_list.Tail = .{ .last = .{ .delta = .full, .since = "" } };

fn invoke(
    watched: anytype,
    comptime callback: Callback,
    row_values: *const session_list.Row,
    archived_values: *const session_list.ArchivedRow,
) !void {
    return switch (callback) {
        .head => watched.head(),
        .row => watched.row(row_values),
        .archived_row => watched.archivedRow(archived_values),
        .tail => watched.tail(tail_argument),
    };
}

fn expectForwarded(
    recorder: Recorder,
    comptime callback: Callback,
    row_values: *const session_list.Row,
    archived_values: *const session_list.ArchivedRow,
) !void {
    for (std.enums.values(Callback)) |other| {
        try std.testing.expectEqual(@as(usize, if (other == callback) 1 else 0), recorder.calls.get(other));
    }
    switch (callback) {
        .head => {},
        .row => try std.testing.expectEqual(@as(?*const session_list.Row, row_values), recorder.seen_row),
        .archived_row => try std.testing.expectEqual(@as(?*const session_list.ArchivedRow, archived_values), recorder.seen_archived),
        .tail => {
            const seen = recorder.seen_tail.?;
            try std.testing.expectEqual(std.meta.Tag(session_list.Tail).last, std.meta.activeTag(seen));
            try std.testing.expectEqual(session_list.ListDelta.full, seen.last.delta);
        },
    }
}

test "Watched forwards each visitor callback and records only a visitor refusal" {
    const row_values: session_list.Row = undefined;
    const archived_values: session_list.ArchivedRow = undefined;
    const callbacks = [_]Callback{ .head, .row, .archived_row, .tail };
    inline for (callbacks) |callback| {
        inline for ([_]bool{ false, true }) |refuse| {
            var watched = session_list_read.Watched(Recorder){ .visitor = .{ .fail = refuse } };
            if (refuse) {
                try std.testing.expectError(error.VisitorRefused, invoke(&watched, callback, &row_values, &archived_values));
            } else {
                try invoke(&watched, callback, &row_values, &archived_values);
            }
            try expectForwarded(watched.visitor, callback, &row_values, &archived_values);
            try std.testing.expectEqual(refuse, watched.failed);

            watched.visitor.fail = false;
            try invoke(&watched, callback, &row_values, &archived_values);
            try std.testing.expectEqual(@as(usize, 2), watched.visitor.calls.get(callback));
            try std.testing.expectEqual(refuse, watched.failed);
        }
    }
}

const PageRecorder = struct {
    rows: usize = 0,
    more: bool = false,

    pub fn head(_: *PageRecorder) !void {}

    pub fn row(self: *PageRecorder, values: *const session_list.Row) !void {
        _ = values;
        self.rows += 1;
    }

    pub fn archivedRow(_: *PageRecorder, values: *const session_list.ArchivedRow) !void {
        _ = values;
    }

    pub fn tail(self: *PageRecorder, values: session_list.Tail) !void {
        self.more = switch (values) {
            .full => true,
            else => false,
        };
    }
};

test "a session list page reports a further page only when a ninth Session follows eight" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const request: protocol.ListSessions = .{};
            var pages: session_list_read.Scratch = undefined;

            var key_buffer: [32]u8 = undefined;
            for (0..session_list.session_list_page_size) |index| {
                const key = try std.fmt.bufPrint(&key_buffer, "page-{d}", .{index});
                _ = try configureTestSession(&storage, key);
            }
            var full_page: PageRecorder = .{};
            try storage.readSessionList(&request, &full_page, &pages);
            try std.testing.expectEqual(session_list.session_list_page_size, full_page.rows);
            try std.testing.expect(!full_page.more);

            const ninth = try std.fmt.bufPrint(&key_buffer, "page-{d}", .{session_list.session_list_page_size});
            _ = try configureTestSession(&storage, ninth);
            var overflowing: PageRecorder = .{};
            try storage.readSessionList(&request, &overflowing, &pages);
            try std.testing.expectEqual(session_list.session_list_page_size, overflowing.rows);
            try std.testing.expect(overflowing.more);
        }
    }.run);
}

const EndRecorder = struct {
    rows: usize = 0,
    references: [session_list.session_list_page_size][64]u8 = undefined,
    lengths: [session_list.session_list_page_size]usize = undefined,
    ends: [session_list.session_list_page_size]u64 = undefined,

    pub fn head(_: *EndRecorder) !void {}

    pub fn row(self: *EndRecorder, values: *const session_list.Row) !void {
        @memcpy(self.references[self.rows][0..values.reference.len], values.reference);
        self.lengths[self.rows] = values.reference.len;
        self.ends[self.rows] = values.end;
        self.rows += 1;
    }

    pub fn archivedRow(_: *EndRecorder, _: *const session_list.ArchivedRow) !void {}

    pub fn tail(_: *EndRecorder, _: session_list.Tail) !void {}

    fn endOf(self: *const EndRecorder, reference: []const u8) !u64 {
        for (0..self.rows) |index| {
            if (std.mem.eql(u8, self.references[index][0..self.lengths[index]], reference)) return self.ends[index];
        }
        return error.SessionMissingFromPage;
    }
};

test "a list page reports each Session's end from its state row, or from its surviving history when a database team deleted that row" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const kept_empty = try configureTestSession(&storage, "kept-empty");
            const kept_history = try configureTestSession(&storage, "kept-history");
            const gone_empty = try configureTestSession(&storage, "gone-empty");
            const gone_history = try configureTestSession(&storage, "gone-history");
            try store_testing.submitTestMessage(&storage, &tmp, "kept-history-input", "kept-history-message", kept_history.slice(), "kept words");
            try store_testing.submitTestMessage(&storage, &tmp, "gone-history-input", "gone-history-message", gone_history.slice(), "gone words");
            _ = (try storage.admitModelAttempt(.message, .{})).?;
            _ = (try storage.admitModelAttempt(.message, .{})).?;
            var pages: session_list_read.Scratch = undefined;
            var before: EndRecorder = .{};
            try storage.readSessionList(&.{}, &before, &pages);
            const surviving_end = try store_testing.queryU64(&storage, "SELECT max(session_position) FROM conversation_entry WHERE session_ref=?1", .{gone_history.slice()});
            try std.testing.expect(surviving_end > 0);

            try store_testing.handDelete(&storage, "DELETE FROM session_state WHERE session_ref=?1", .{gone_empty.slice()});
            try store_testing.handDelete(&storage, "DELETE FROM session_state WHERE session_ref=?1", .{gone_history.slice()});
            var after: EndRecorder = .{};
            try storage.readSessionList(&.{}, &after, &pages);
            try std.testing.expectEqual(@as(usize, 4), after.rows);
            try std.testing.expectEqual(try before.endOf(kept_empty.slice()), try after.endOf(kept_empty.slice()));
            try std.testing.expectEqual(try before.endOf(kept_history.slice()), try after.endOf(kept_history.slice()));
            try std.testing.expectEqual(@as(u64, 0), try after.endOf(gone_empty.slice()));
            try std.testing.expectEqual(surviving_end, try after.endOf(gone_history.slice()));
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}
