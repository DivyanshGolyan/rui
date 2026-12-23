const std = @import("std");
const Purpose = @import("turn_policy.zig").Purpose;

pub const Use = enum { history, selected_base };

pub const Kind = enum(u8) {
    reasoning = 1,
    message = 2,
    function_call = 3,
    compaction = 4,
    web_search_call = 5,
    reasoning_deadline = 6,
    current_time_reminder = 7,
    clock_call = 8,
    clock_call_output = 9,
    configuration_update = 10,
};

pub const Publication = struct {
    call: bool,
    entry: bool,

    pub fn of(purpose: Purpose, kind: Kind, hosted: bool) Publication {
        return .{ .call = kind == .function_call or hosted, .entry = purpose == .assistant_response and kind == .message };
    }
};

test "a settled item publishes as a call when it is a function call or a hosted action, and as an entry only as an assistant response's message" {
    const Row = struct { purpose: Purpose, kind: Kind, hosted: bool, want: Publication };
    for ([_]Row{
        .{ .purpose = .assistant_response, .kind = .message, .hosted = false, .want = .{ .call = false, .entry = true } },
        .{ .purpose = .compaction, .kind = .message, .hosted = false, .want = .{ .call = false, .entry = false } },
        .{ .purpose = .assistant_response, .kind = .function_call, .hosted = false, .want = .{ .call = true, .entry = false } },
        .{ .purpose = .compaction, .kind = .function_call, .hosted = false, .want = .{ .call = true, .entry = false } },
        .{ .purpose = .assistant_response, .kind = .web_search_call, .hosted = true, .want = .{ .call = true, .entry = false } },
        .{ .purpose = .assistant_response, .kind = .web_search_call, .hosted = false, .want = .{ .call = false, .entry = false } },
        .{ .purpose = .assistant_response, .kind = .reasoning, .hosted = false, .want = .{ .call = false, .entry = false } },
        .{ .purpose = .assistant_response, .kind = .compaction, .hosted = false, .want = .{ .call = false, .entry = false } },
        .{ .purpose = .compaction, .kind = .compaction, .hosted = false, .want = .{ .call = false, .entry = false } },
        .{ .purpose = .assistant_response, .kind = .message, .hosted = true, .want = .{ .call = true, .entry = true } },
        .{ .purpose = .assistant_response, .kind = .reasoning_deadline, .hosted = false, .want = .{ .call = false, .entry = false } },
        .{ .purpose = .assistant_response, .kind = .current_time_reminder, .hosted = false, .want = .{ .call = false, .entry = false } },
        .{ .purpose = .assistant_response, .kind = .clock_call, .hosted = false, .want = .{ .call = false, .entry = false } },
        .{ .purpose = .assistant_response, .kind = .clock_call_output, .hosted = false, .want = .{ .call = false, .entry = false } },
        .{ .purpose = .compaction, .kind = .configuration_update, .hosted = false, .want = .{ .call = false, .entry = false } },
        .{ .purpose = .compaction, .kind = .reasoning_deadline, .hosted = false, .want = .{ .call = false, .entry = false } },
    }) |row| try std.testing.expectEqual(row.want, Publication.of(row.purpose, row.kind, row.hosted));
}
