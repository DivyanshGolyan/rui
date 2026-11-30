const std = @import("std");
const protocol = @import("../../protocol.zig");
const session_list = @import("../../session_list.zig");
const Store = @import("../Store.zig").Store;
const session_list_read = @import("../domain/session_list_read.zig");
const store_testing = @import("../testing.zig");
const configureTestSession = store_testing.configureTestSession;

const Refusing = struct {
    fail: bool,
    calls: usize = 0,

    fn refuse(self: *Refusing) error{VisitorRefused}!void {
        self.calls += 1;
        if (self.fail) return error.VisitorRefused;
    }

    pub fn head(self: *Refusing) !void {
        return self.refuse();
    }

    pub fn row(self: *Refusing, values: *const session_list.Row) !void {
        _ = values;
        return self.refuse();
    }

    pub fn archivedRow(self: *Refusing, values: *const session_list.ArchivedRow) !void {
        _ = values;
        return self.refuse();
    }

    pub fn tail(self: *Refusing, values: session_list.Tail) !void {
        _ = values;
        return self.refuse();
    }
};

test "Watched forwards every visitor call and records only a visitor refusal" {
    var accepting = session_list_read.Watched(Refusing){ .visitor = .{ .fail = false } };
    try accepting.head();
    try accepting.tail(.{ .last = .{ .delta = .full, .since = "" } });
    try std.testing.expect(!accepting.failed);
    try std.testing.expectEqual(@as(usize, 2), accepting.visitor.calls);

    var refusing = session_list_read.Watched(Refusing){ .visitor = .{ .fail = true } };
    try std.testing.expectError(error.VisitorRefused, refusing.head());
    try std.testing.expect(refusing.failed);
    try std.testing.expectEqual(@as(usize, 1), refusing.visitor.calls);
}

// Records the shape of the tail, which says whether a further page follows.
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
