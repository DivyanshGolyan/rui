const std = @import("std");
const diagnostic = @import("diagnostic.zig");
const session_id = @import("session_id.zig");
const change_ring = @import("change_ring.zig");
const Bounded = @import("bounded.zig").Bounded;

pub const ActionEdge = enum(u8) { attempted = 1, unattempted = 2, legacy_terminal = 3 };

pub const Subject = union(enum) {
    model: struct { operation: u64, attempt: u64 },
    action: struct { id: u64, occurrence: u64, edge: ActionEdge },

    pub fn valid(self: Subject) bool {
        const max = std.math.maxInt(i64);
        return switch (self) {
            .model => |m| m.operation > 0 and m.operation <= max and m.attempt > 0 and m.attempt <= @import("retry_policy.zig").maximum_attempts,
            .action => |a| a.id > 0 and a.id <= max and a.occurrence <= max and (a.edge == .unattempted or a.occurrence > 0),
        };
    }
};

pub const Cursor = struct {
    session: change_ring.Id,
    created_seq: u64,
    after: Subject,
};

pub const Request = struct {
    session: Bounded(session_id.max_reference_bytes) = .{},
    selector: union(enum) { one: Subject, list: ?Cursor } = .{ .list = null },

    pub fn validate(self: *const Request) error{InvalidCursor}!void {
        switch (self.selector) {
            .one => |subject| if (!subject.valid()) return error.InvalidCursor,
            .list => |maybe| if (maybe) |cursor| {
                if (!session_id.valid(&cursor.session) or cursor.created_seq == 0 or cursor.created_seq > std.math.maxInt(i64) or !cursor.after.valid()) return error.InvalidCursor;
            },
        }
    }
};

pub const DecoderReason = @import("output_rejection.zig").Reason;

pub const Row = struct {
    decoder_reason: ?DecoderReason = null,
    subject: Subject,
    observed_at: u64,
    retry_due_ms: ?u64 = null,
    evidence: ?diagnostic.Evidence,
    claimed: bool = false,
    settled: bool = true,

    pub fn accepts(self: Row, reason: DecoderReason) bool {
        return self.subject == .model and self.settled and !self.claimed and self.retry_due_ms == null and
            @import("output_rejection.zig").matches(reason, (self.evidence orelse return false).primary);
    }
};

pub const Page = struct {
    pub const capacity = 16;
    rows: [capacity]Row = undefined,
    count: u8 = 0,
    next: ?Cursor = null,
};

test "failure facts constrain subject keys and continuation bounds before lookup" {
    const model: Subject = .{ .model = .{ .operation = 1, .attempt = 1 } };
    const refusal: Subject = .{ .action = .{ .id = 1, .occurrence = 0, .edge = .unattempted } };
    try std.testing.expect(model.valid() and refusal.valid());
    const invalid = [_]Subject{
        .{ .model = .{ .operation = 0, .attempt = 1 } },
        .{ .model = .{ .operation = 1, .attempt = 0 } },
        .{ .model = .{ .operation = 1, .attempt = @import("retry_policy.zig").maximum_attempts + 1 } },
        .{ .action = .{ .id = std.math.maxInt(u64), .occurrence = 1, .edge = .attempted } },
        .{ .action = .{ .id = 1, .occurrence = 0, .edge = .attempted } },
        .{ .action = .{ .id = 1, .occurrence = 0, .edge = .legacy_terminal } },
    };
    for (invalid) |subject| {
        var request: Request = .{ .selector = .{ .one = subject } };
        try std.testing.expectError(error.InvalidCursor, request.validate());
        request.selector = .{ .list = .{ .session = "d8mv7p".*, .created_seq = 1, .after = subject } };
        try std.testing.expectError(error.InvalidCursor, request.validate());
    }
    var request: Request = .{ .selector = .{ .list = .{ .session = "d8mv7p".*, .created_seq = 0, .after = model } } };
    try std.testing.expectError(error.InvalidCursor, request.validate());
    request.selector.list.?.created_seq = 1;
    try request.validate();
    request.selector.list.?.session = "!!!!!!".*;
    try std.testing.expectError(error.InvalidCursor, request.validate());
}
