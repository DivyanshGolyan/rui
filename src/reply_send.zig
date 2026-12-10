const std = @import("std");

pub const window_inactivity_ns = 60 * 1_000_000_000;

pub const Body = enum { none, json, windowed };

pub const Cursor = struct {
    body: Body,
    header_sent: usize,
    header_length: usize,
    offset: u64,
    end: u64,
    window_sent: usize,
    window_length: usize,
    absolute_deadline: bool,
};

pub const Send = enum { complete, header, json, fill, window };

pub fn next(cursor: Cursor, past_deadline: bool) Expired!Send {
    if (cursor.body == .none) return .complete;
    if (past_deadline) return expired(cursor.absolute_deadline);
    if (cursor.header_sent < cursor.header_length) return .header;
    if (cursor.offset == cursor.end) return .complete;
    if (cursor.body == .json) return .json;
    return if (cursor.window_sent == cursor.window_length) .fill else .window;
}

pub const Expired = error{ ExchangeDeadlineExceeded, TransferInactive };

pub fn expired(absolute_deadline: bool) Expired {
    return if (absolute_deadline) error.ExchangeDeadlineExceeded else error.TransferInactive;
}

test "a reply sends its header, then its body to the end, refilling a drained window for a stored body, until its deadline passes" {
    const Row = struct { cursor: Cursor, send: Send };
    const pending_json: Cursor = .{ .body = .json, .header_sent = 0, .header_length = 40, .offset = 0, .end = 9, .window_sent = 0, .window_length = 0, .absolute_deadline = true };
    for ([_]Row{
        .{ .cursor = .{ .body = .none, .header_sent = 0, .header_length = 0, .offset = 0, .end = 0, .window_sent = 0, .window_length = 0, .absolute_deadline = false }, .send = .complete },
        .{ .cursor = .{ .body = .none, .header_sent = 0, .header_length = 40, .offset = 0, .end = 9, .window_sent = 0, .window_length = 0, .absolute_deadline = false }, .send = .complete },
        .{ .cursor = .{ .body = .json, .header_sent = 0, .header_length = 40, .offset = 0, .end = 9, .window_sent = 0, .window_length = 0, .absolute_deadline = false }, .send = .header },
        .{ .cursor = .{ .body = .json, .header_sent = 39, .header_length = 40, .offset = 0, .end = 0, .window_sent = 0, .window_length = 0, .absolute_deadline = false }, .send = .header },
        .{ .cursor = .{ .body = .windowed, .header_sent = 10, .header_length = 40, .offset = 0, .end = 9, .window_sent = 0, .window_length = 9, .absolute_deadline = false }, .send = .header },
        .{ .cursor = .{ .body = .json, .header_sent = 40, .header_length = 40, .offset = 0, .end = 9, .window_sent = 0, .window_length = 0, .absolute_deadline = false }, .send = .json },
        .{ .cursor = .{ .body = .json, .header_sent = 40, .header_length = 40, .offset = 9, .end = 9, .window_sent = 0, .window_length = 0, .absolute_deadline = false }, .send = .complete },
        .{ .cursor = .{ .body = .json, .header_sent = 40, .header_length = 40, .offset = 0, .end = 0, .window_sent = 0, .window_length = 0, .absolute_deadline = false }, .send = .complete },
        .{ .cursor = .{ .body = .windowed, .header_sent = 40, .header_length = 40, .offset = 0, .end = 9, .window_sent = 0, .window_length = 0, .absolute_deadline = false }, .send = .fill },
        .{ .cursor = .{ .body = .windowed, .header_sent = 40, .header_length = 40, .offset = 4, .end = 9, .window_sent = 4, .window_length = 4, .absolute_deadline = false }, .send = .fill },
        .{ .cursor = .{ .body = .windowed, .header_sent = 40, .header_length = 40, .offset = 4, .end = 9, .window_sent = 4, .window_length = 5, .absolute_deadline = false }, .send = .window },
        .{ .cursor = .{ .body = .windowed, .header_sent = 40, .header_length = 40, .offset = 0, .end = 9, .window_sent = 0, .window_length = 9, .absolute_deadline = false }, .send = .window },
        .{ .cursor = .{ .body = .windowed, .header_sent = 40, .header_length = 40, .offset = 9, .end = 9, .window_sent = 9, .window_length = 9, .absolute_deadline = false }, .send = .complete },
        .{ .cursor = .{ .body = .windowed, .header_sent = 40, .header_length = 40, .offset = 9, .end = 9, .window_sent = 0, .window_length = 4, .absolute_deadline = false }, .send = .complete },
    }) |row| {
        try std.testing.expectEqual(row.send, try next(row.cursor, false));
        var late = row.cursor;
        late.absolute_deadline = false;
        if (row.cursor.body == .none) {
            try std.testing.expectEqual(Send.complete, try next(late, true));
        } else try std.testing.expectError(error.TransferInactive, next(late, true));
    }
    try std.testing.expectError(error.ExchangeDeadlineExceeded, next(pending_json, true));
    var finished = pending_json;
    finished.header_sent = 40;
    finished.offset = 9;
    try std.testing.expectError(error.ExchangeDeadlineExceeded, next(finished, true));
    try std.testing.expectEqual(Send.complete, try next(finished, false));
}

test "a reply past its deadline names the absolute budget it exceeded, or else its inactivity" {
    try std.testing.expectEqual(error.ExchangeDeadlineExceeded, expired(true));
    try std.testing.expectEqual(error.TransferInactive, expired(false));
}
