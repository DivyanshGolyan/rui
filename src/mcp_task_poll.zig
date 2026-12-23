const std = @import("std");
const reply = @import("mcp/reply.zig");
const result_text = @import("mcp/result_text.zig");

pub const min_poll_ms = 1_000;
pub const max_poll_ms = 60_000;
pub const default_poll_ms = 5_000;

pub const Want = enum { poll, cancel };

pub fn delayMs(advised: ?u64) u64 {
    return std.math.clamp(advised orelse default_poll_ms, min_poll_ms, max_poll_ms);
}

pub fn expired(handed_at_s: u64, ttl_ms: ?u64, now_unix_ms: u64) bool {
    const ttl = ttl_ms orelse return false;
    return now_unix_ms >= (handed_at_s *| 1000) +| ttl;
}

pub const Advice = struct { delay_ms: u64, ttl_ms: ?u64 };

pub const Next = union(enum) { drop, retry, advised: Advice, question, settle };

pub fn after(want: Want, ending: ?result_text.Ending, ttl_ms: ?u64) Next {
    if (want == .cancel) return .drop;
    return switch (ending orelse return .retry) {
        .not_sent, .lost, .timed_out => .retry,
        .truncated, .oversized => .settle,
        .outcome => |outcome| switch (outcome) {
            .task_lost => |lost| if (lost == .unreadable) .retry else .settle,
            .task => |task| switch (task.status) {
                .working => .{ .advised = .{ .delay_ms = delayMs(task.poll_interval_ms), .ttl_ms = task.ttl_ms orelse ttl_ms } },
                .input_required => .question,
                .completed, .failed, .cancelled => .settle,
            },
            .waiting, .result, .server_error, .refused => .settle,
        },
    };
}

test "a poll waits the server's advice between one second and one minute" {
    try std.testing.expectEqual(@as(u64, default_poll_ms), delayMs(null));
    try std.testing.expectEqual(@as(u64, min_poll_ms), delayMs(0));
    try std.testing.expectEqual(@as(u64, 2_500), delayMs(2_500));
    try std.testing.expectEqual(@as(u64, max_poll_ms), delayMs(3_600_000));
}

test "a task's time to live passes only when it has one and it has run out" {
    try std.testing.expect(!expired(100, null, std.math.maxInt(u64)));
    try std.testing.expect(!expired(100, 5_000, 104_999));
    try std.testing.expect(expired(100, 5_000, 105_000));
    try std.testing.expect(expired(std.math.maxInt(u64), 1, std.math.maxInt(u64)));
}

test "a finished task poll retries on loss, follows a working task's advice, asks its question, and otherwise settles" {
    const answer: reply.Answer = .{ .bytes = "{}", .id = 1, .extent = .cut };
    const rpc: reply.RpcError = .{ .code = -32602, .message = "bad", .data = null };
    const task = struct {
        fn of(status: reply.TaskStatus, ttl_ms: ?u64, poll_interval_ms: ?u64) result_text.Ending {
            return .{ .outcome = .{ .task = .{ .id = "t", .status = status, .ttl_ms = ttl_ms, .poll_interval_ms = poll_interval_ms } } };
        }
    };
    const Row = struct { want: Want = .poll, ending: ?result_text.Ending, want_next: Next };
    for ([_]Row{
        .{ .want = .cancel, .ending = task.of(.working, null, null), .want_next = .drop },
        .{ .want = .cancel, .ending = null, .want_next = .drop },
        .{ .want = .cancel, .ending = .{ .lost = error.BrokenPipe }, .want_next = .drop },
        .{ .ending = null, .want_next = .retry },
        .{ .ending = .{ .not_sent = error.ConnectionRefused }, .want_next = .retry },
        .{ .ending = .{ .lost = error.BrokenPipe }, .want_next = .retry },
        .{ .ending = .{ .timed_out = .{ .after_ms = 5, .sent = true } }, .want_next = .retry },
        .{ .ending = .{ .truncated = answer }, .want_next = .settle },
        .{ .ending = .{ .oversized = answer }, .want_next = .settle },
        .{ .ending = .{ .outcome = reply.readTaskAnswer(.{ .id = 1, .status = 403, .bytes = "forbidden", .format = null }, "t") }, .want_next = .settle },
        .{ .ending = .{ .outcome = .{ .task_lost = .{ .unreadable = .{ .status = 502, .body = "" } } } }, .want_next = .retry },
        .{ .ending = .{ .outcome = .{ .task_lost = .{ .rpc_error = rpc } } }, .want_next = .settle },
        .{ .ending = task.of(.working, null, null), .want_next = .{ .advised = .{ .delay_ms = default_poll_ms, .ttl_ms = 9_000 } } },
        .{ .ending = task.of(.working, 20_000, 500), .want_next = .{ .advised = .{ .delay_ms = min_poll_ms, .ttl_ms = 20_000 } } },
        .{ .ending = task.of(.working, null, 3_600_000), .want_next = .{ .advised = .{ .delay_ms = max_poll_ms, .ttl_ms = 9_000 } } },
        .{ .ending = task.of(.input_required, null, null), .want_next = .question },
        .{ .ending = task.of(.completed, null, null), .want_next = .settle },
        .{ .ending = task.of(.failed, null, null), .want_next = .settle },
        .{ .ending = task.of(.cancelled, null, null), .want_next = .settle },
        .{ .ending = .{ .outcome = .waiting }, .want_next = .settle },
        .{ .ending = .{ .outcome = .{ .result = .{ .is_error = false, .content = "[]", .structured = null } } }, .want_next = .settle },
        .{ .ending = .{ .outcome = .{ .server_error = rpc } }, .want_next = .settle },
        .{ .ending = .{ .outcome = .{ .refused = .{ .status = 403, .body = "" } } }, .want_next = .settle },
    }) |row| try std.testing.expectEqualDeep(row.want_next, after(row.want, row.ending, 9_000));
}
