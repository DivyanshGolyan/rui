const std = @import("std");
const authorize = @import("authorize.zig");

pub const max_connections = 8;

pub fn Sources(comptime Listener: type, comptime Handle: type) type {
    return struct {
        pub const Listening = struct { listener: Listener, handle: Handle };

        pub const Paste = struct { open: bool, handle: ?Handle };

        pub const Source = union(enum) {
            listener: Listener,
            paste,
            connection: usize,
        };

        pub const Entry = struct { handle: Handle, source: Source };

        pub const PasteMode = enum { closed, polled, read_unpolled };

        pub const Poll = struct {
            entries: [2 + max_connections]Entry,
            count: usize,
            paste: PasteMode,

            pub fn polled(self: *const Poll) []const Entry {
                return self.entries[0..self.count];
            }

            pub fn readsPaste(self: *const Poll) bool {
                return self.paste == .read_unpolled;
            }
        };

        pub const Plan = union(enum) {
            no_answer_source,
            poll: Poll,
        };

        pub fn plan(listening: ?Listening, paste: Paste, connections: [max_connections]?Handle) Plan {
            const polled_paste: ?Handle = if (paste.open) paste.handle else null;
            const mode: PasteMode = if (polled_paste != null) .polled else if (paste.open) .read_unpolled else .closed;
            var poll: Poll = .{ .entries = undefined, .count = 0, .paste = mode };
            if (listening) |open| poll = with(poll, .{ .handle = open.handle, .source = .{ .listener = open.listener } });
            if (polled_paste) |handle| poll = with(poll, .{ .handle = handle, .source = .paste });
            for (connections, 0..) |connection, index| if (connection) |handle| {
                poll = with(poll, .{ .handle = handle, .source = .{ .connection = index } });
            };
            if (poll.count == 0 and mode == .closed) return .no_answer_source;
            return .{ .poll = poll };
        }

        fn with(poll: Poll, entry: Entry) Poll {
            var grown = poll;
            grown.entries[grown.count] = entry;
            grown.count += 1;
            return grown;
        }

        pub fn freeSlot(connections: [max_connections]?Handle) ?usize {
            for (connections, 0..) |connection, index| if (connection == null) return index;
            return null;
        }
    };
}

pub const Received = union(enum) {
    hung_up,
    partial,
    not_found,
    target: []const u8,
};

pub fn received(read: usize, request: []const u8) Received {
    if (read == 0) return .hung_up;
    const target = requestTarget(request) catch return .not_found;
    return if (target) |found| .{ .target = found } else .partial;
}

pub fn requestTarget(request: []const u8) error{NotCallbackAddress}!?[]const u8 {
    const end = std.mem.indexOf(u8, request, "\r\n") orelse {
        if (request.len >= authorize.max_request_line_bytes) return error.NotCallbackAddress;
        return null;
    };
    var words = std.mem.splitScalar(u8, request[0..end], ' ');
    const method = words.next().?;
    const target = words.next() orelse return error.NotCallbackAddress;
    const version = words.next() orelse return error.NotCallbackAddress;
    if (!std.mem.eql(u8, method, "GET") or words.next() != null or !std.mem.startsWith(u8, version, "HTTP/1.") or target.len == 0)
        return error.NotCallbackAddress;
    return target;
}

const TestSources = Sources(u8, i32);
const none: [max_connections]?i32 = @splat(null);

fn opened(handles: []const struct { usize, i32 }) [max_connections]?i32 {
    var connections = none;
    for (handles) |handle| connections[handle[0]] = handle[1];
    return connections;
}

test "the wait polls its listener, a paste it can poll and every open connection, and ends when nothing is left to answer" {
    const Row = struct {
        listening: ?TestSources.Listening,
        paste: TestSources.Paste,
        connections: [max_connections]?i32,
        want: union(enum) { no_answer_source, poll: struct { entries: []const TestSources.Entry, paste: TestSources.PasteMode } },
    };
    const rows = [_]Row{
        .{ .listening = null, .paste = .{ .open = false, .handle = null }, .connections = none, .want = .no_answer_source },
        .{ .listening = null, .paste = .{ .open = true, .handle = null }, .connections = none, .want = .{ .poll = .{ .entries = &.{}, .paste = .read_unpolled } } },
        .{ .listening = null, .paste = .{ .open = false, .handle = 4 }, .connections = none, .want = .no_answer_source },
        .{ .listening = null, .paste = .{ .open = true, .handle = 4 }, .connections = none, .want = .{ .poll = .{ .entries = &.{.{ .handle = 4, .source = .paste }}, .paste = .polled } } },
        .{ .listening = .{ .listener = 7, .handle = 3 }, .paste = .{ .open = false, .handle = null }, .connections = none, .want = .{ .poll = .{ .entries = &.{.{ .handle = 3, .source = .{ .listener = 7 } }}, .paste = .closed } } },
        .{ .listening = .{ .listener = 7, .handle = 3 }, .paste = .{ .open = false, .handle = 4 }, .connections = none, .want = .{ .poll = .{ .entries = &.{.{ .handle = 3, .source = .{ .listener = 7 } }}, .paste = .closed } } },
        .{ .listening = null, .paste = .{ .open = false, .handle = null }, .connections = opened(&.{.{ 5, 9 }}), .want = .{ .poll = .{ .entries = &.{.{ .handle = 9, .source = .{ .connection = 5 } }}, .paste = .closed } } },
        .{
            .listening = .{ .listener = 7, .handle = 3 },
            .paste = .{ .open = true, .handle = 4 },
            .connections = opened(&.{ .{ 0, 10 }, .{ 7, 17 } }),
            .want = .{ .poll = .{ .entries = &.{
                .{ .handle = 3, .source = .{ .listener = 7 } },
                .{ .handle = 4, .source = .paste },
                .{ .handle = 10, .source = .{ .connection = 0 } },
                .{ .handle = 17, .source = .{ .connection = 7 } },
            }, .paste = .polled } },
        },
        .{
            .listening = .{ .listener = 7, .handle = 3 },
            .paste = .{ .open = true, .handle = null },
            .connections = @splat(1),
            .want = .{ .poll = .{ .entries = &.{
                .{ .handle = 3, .source = .{ .listener = 7 } },
                .{ .handle = 1, .source = .{ .connection = 0 } },
                .{ .handle = 1, .source = .{ .connection = 1 } },
                .{ .handle = 1, .source = .{ .connection = 2 } },
                .{ .handle = 1, .source = .{ .connection = 3 } },
                .{ .handle = 1, .source = .{ .connection = 4 } },
                .{ .handle = 1, .source = .{ .connection = 5 } },
                .{ .handle = 1, .source = .{ .connection = 6 } },
                .{ .handle = 1, .source = .{ .connection = 7 } },
            }, .paste = .read_unpolled } },
        },
    };
    for (rows) |row| {
        const got = TestSources.plan(row.listening, row.paste, row.connections);
        switch (row.want) {
            .no_answer_source => try std.testing.expectEqual(TestSources.Plan.no_answer_source, got),
            .poll => |want| {
                try std.testing.expect(got == .poll);
                try std.testing.expectEqual(want.paste, got.poll.paste);
                try std.testing.expectEqual(want.paste == .read_unpolled, got.poll.readsPaste());
                try std.testing.expectEqualSlices(TestSources.Entry, want.entries, got.poll.polled());
            },
        }
    }
}

test "an accepted connection takes the first free slot, and none is left when every slot is open" {
    const Row = struct { connections: [max_connections]?i32, want: ?usize };
    const rows = [_]Row{
        .{ .connections = none, .want = 0 },
        .{ .connections = opened(&.{ .{ 0, 1 }, .{ 1, 2 }, .{ 3, 4 } }), .want = 2 },
        .{ .connections = opened(&.{ .{ 0, 1 }, .{ 1, 1 }, .{ 2, 1 }, .{ 3, 1 }, .{ 4, 1 }, .{ 5, 1 }, .{ 6, 1 } }), .want = 7 },
        .{ .connections = @splat(1), .want = null },
    };
    for (rows) |row| try std.testing.expectEqual(row.want, TestSources.freeSlot(row.connections));
}

test "a connection's read hangs up, waits for its request line, refuses it, or names the target to judge" {
    const endless: [authorize.max_request_line_bytes]u8 = @splat('a');
    const Row = struct { read: usize, request: []const u8, want: Received };
    const rows = [_]Row{
        .{ .read = 0, .request = "GET /ok HTTP/1.1\r\n", .want = .hung_up },
        .{ .read = 0, .request = "", .want = .hung_up },
        .{ .read = 3, .request = "GET", .want = .partial },
        .{ .read = 1, .request = "GET /auth/callback?code=c HTTP/1.1\r", .want = .partial },
        .{ .read = 1, .request = endless[0 .. endless.len - 1], .want = .partial },
        .{ .read = 1, .request = &endless, .want = .not_found },
        .{ .read = 4, .request = "POST /auth/callback HTTP/1.1\r\n", .want = .not_found },
        .{ .read = 4, .request = "GET /auth/callback?code=c HTTP/1.1\r\nHost: 127.0.0.1\r\n", .want = .{ .target = "/auth/callback?code=c" } },
    };
    for (rows) |row| {
        const got = received(row.read, row.request);
        switch (row.want) {
            .target => |want| try std.testing.expectEqualStrings(want, got.target),
            else => try std.testing.expectEqual(row.want, got),
        }
    }
}

test "the listener reads a GET's target once its request line ends" {
    try std.testing.expectEqualStrings("/auth/callback?code=c", (try requestTarget("GET /auth/callback?code=c HTTP/1.1\r\nHost: 127.0.0.1\r\n")).?);
    try std.testing.expectEqualStrings("/favicon.ico", (try requestTarget("GET /favicon.ico HTTP/1.0\r\n")).?);
    for ([_][]const u8{ "", "GET /auth/callback?code=c HTTP/1.1", "GET /auth/callback?code=c HTTP/1.1\r" }) |partial|
        try std.testing.expectEqual(@as(?[]const u8, null), try requestTarget(partial));
    for ([_][]const u8{
        "POST /auth/callback HTTP/1.1\r\n",
        "GET /auth/callback\r\n",
        "GET  HTTP/1.1\r\n",
        "GET /a b HTTP/1.1\r\n",
        "GET /auth/callback HTTP/2\r\n",
        "\r\n",
    }) |refused| try std.testing.expectError(error.NotCallbackAddress, requestTarget(refused));
    const endless: [authorize.max_request_line_bytes]u8 = @splat('a');
    try std.testing.expectEqual(@as(?[]const u8, null), try requestTarget(endless[0 .. endless.len - 1]));
    try std.testing.expectError(error.NotCallbackAddress, requestTarget(&endless));
}
