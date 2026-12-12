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

test "a Session whose state row a database team deleted leaves the other Sessions on its list page readable" {
    try store_testing.forEachEngine(struct {
        fn run(case: *store_testing.Case) !void {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var storage: Store = undefined;
            try store_testing.testingStore(case, &storage, &tmp, std.testing.io);
            defer storage.close() catch unreachable;
            const gone = try configureTestSession(&storage, "state-gone");
            _ = try configureTestSession(&storage, "state-kept");
            try store_testing.handDelete(&storage, "DELETE FROM session_state WHERE session_ref=?1", .{gone.slice()});
            var pages: session_list_read.Scratch = undefined;
            var page: PageRecorder = .{};
            try storage.readSessionList(&.{}, &page, &pages);
            try std.testing.expectEqual(@as(usize, 2), page.rows);
            try std.testing.expect(!storage.isFenced());
        }
    }.run);
}
