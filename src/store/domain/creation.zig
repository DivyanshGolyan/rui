const std = @import("std");
const Bounded = @import("../../bounded.zig").Bounded;
const connection = @import("../../connection.zig");
const session_id = @import("../../session_id.zig");
const store_slice = @import("../../store_slice.zig");
const rsql = @import("../rsql.zig");
const saved_configuration = @import("saved_configuration.zig");
const tool_offer = @import("tool_offer.zig");

const Id = @import("../../change_ring.zig").Id;
const Ref = Bounded(session_id.bytes);
const CommandKey = Bounded(@import("../../idempotency_key.zig").max_bytes);
const Settings = saved_configuration.CurrentConfiguration;
const Model = @FieldType(Settings, "model");

pub const Key = struct {
    sender: saved_configuration.Birth,
    target: saved_configuration.Birth,
    outbox_id: u64,

    pub fn child(key: *const Key) *const [session_id.bytes]u8 {
        return &key.target.ref;
    }
};

pub const Source = enum {
    configure,
    message,
    attached_agent,
    standalone_agent,

    pub fn agent(source: Source) bool {
        return source == .attached_agent or source == .standalone_agent;
    }
};
pub const Action = struct {
    action_id: u64,
    parent_operation_id: u64,
    turn_id: u64,
    choice: ?struct { model: Model, connection: connection.Name } = null,
};

pub const Capture = struct {
    kind: enum { skill, agents_md },
    name_or_directory: []const u8,
    content_id: u64,
    bytes: u64 = 0,
};

pub const Instruction = struct {
    catalog_content_id: u64,
    content_id: u64,
    text: @import("../../history_totals.zig").Sized,
};

pub const Request = struct {
    key: Key,
    source: Source,
    command_key: CommandKey,
    input_digest: [32]u8,
    workspace_digest: [32]u8,
    settings: Settings,
    creator: ?Id = null,
    offer: tool_offer.Stored = .{},
    compaction_choice: ?bool = null,
    supplied_instructions: bool = false,
    catalog: ?Instruction = null,
    task_content_id: ?u64 = null,
    action: ?Action = null,
    captures: []const Capture = &.{},

    pub fn birth(request: *const Request) saved_configuration.Birth {
        return request.key.target;
    }

    pub fn parent(request: *const Request) ?saved_configuration.Birth {
        return if (request.source == .standalone_agent) null else request.key.sender;
    }
};

pub fn newReference(io: std.Io, reference: *[session_id.bytes]u8) !void {
    try std.Io.randomSecure(io, reference);
    for (reference) |*byte| byte.* = session_id.alphabet[byte.* & 31];
}

/// Draws references until one homes on `index` of `count` lanes.
pub fn newHomedReference(io: std.Io, out: *[session_id.bytes]u8, index: u8, count: u8) !void {
    std.debug.assert(index < count);
    while (true) {
        try newReference(io, out);
        if (store_slice.home(out, count) == index) return;
    }
}

test "newHomedReference draws a reference that homes on each lane" {
    for ([_]u8{ 1, 2, 4, 16 }) |count| {
        var index: u8 = 0;
        while (index < count) : (index += 1) {
            var reference: [session_id.bytes]u8 = undefined;
            try newHomedReference(std.testing.io, &reference, index, count);
            try std.testing.expectEqual(index, store_slice.home(&reference, count));
            for (reference) |byte| {
                try std.testing.expect(std.mem.indexOfScalar(u8, session_id.alphabet, byte) != null);
            }
        }
    }
}

pub const reference_taken = rsql.Read(.{
    .sql = "SELECT EXISTS(SELECT 1 FROM session WHERE session_ref=?1) OR " ++
        "EXISTS(SELECT 1 FROM birth_reservation WHERE target_ref=?1) AS taken",
    .Args = struct { reference: Ref },
    .Row = struct { taken: bool },
    .cardinality = .one,
});
