const std = @import("std");
const replay_binding = @import("replay_binding.zig");
const replay_recipe = @import("replay_recipe.zig");
const turn_policy = @import("turn_policy.zig");

pub const Latest = struct {
    first_admission: u64,
    compaction: bool,
    host: bool,
    resolution: []const u8,
    active: bool,
    producer: replay_binding.Binding,
};

pub const Stored = struct {
    has_operation: bool,
    first_admission: ?u64,
    compaction: ?bool,
    host: bool,
    resolution: []const u8,
    active: bool,
    producer: replay_binding.Binding,

    pub fn latest(stored: Stored) error{CorruptStore}!Latest {
        if (!stored.has_operation) return error.CorruptStore;
        return .{
            .first_admission = stored.first_admission orelse return error.CorruptStore,
            .compaction = stored.compaction orelse return error.CorruptStore,
            .host = stored.host,
            .resolution = stored.resolution,
            .active = stored.active,
            .producer = stored.producer,
        };
    }
};

pub fn asksNextInput(compaction: bool, active: bool) bool {
    return compaction and !active;
}

pub fn of(latest: Latest, next_first: ?u64, request: replay_binding.Binding) turn_policy.Previous {
    const same_model = replay_recipe.Base.replays(if (latest.compaction and latest.host) .host else .provider, latest.producer, request);
    return .{
        .purpose = if (latest.compaction and same_model) .compaction else .assistant_response,
        .context_overflow = same_model and turn_policy.Resolution.parse(latest.resolution) == .context_overflow,
        .turn_active = latest.active,
        .same_input_prefix = same_model and asksNextInput(latest.compaction, latest.active) and if (next_first) |next| next == latest.first_admission else false,
    };
}

test "only a finished compaction asks for the next input" {
    const Row = struct { compaction: bool, active: bool, want: bool };
    for ([_]Row{
        .{ .compaction = true, .active = false, .want = true },
        .{ .compaction = true, .active = true, .want = false },
        .{ .compaction = false, .active = false, .want = false },
        .{ .compaction = false, .active = true, .want = false },
    }) |row| try std.testing.expectEqual(row.want, asksNextInput(row.compaction, row.active));
}

test "a latest turn needs its operation, first admission and purpose, and counts as a compaction, an overflow or the same input prefix only when the request replays what it wrote" {
    const Name = @import("connection.zig").Name;
    const model_a: replay_binding.Binding = .{ .wire = .{ .connection = Name.parse("marlin").?, .dialect = .openai_responses }, .model = "a" };
    const model_b: replay_binding.Binding = .{ .wire = .{ .connection = Name.parse("marlin").?, .dialect = .openai_responses }, .model = "b" };
    const other_wire: replay_binding.Binding = .{ .wire = .{ .connection = Name.parse("codex").?, .dialect = .anthropic_messages }, .model = "a" };
    const base: Stored = .{ .has_operation = true, .first_admission = 7, .compaction = false, .host = false, .resolution = "", .active = true, .producer = model_a };
    const Want = union(enum) { corrupt, previous: turn_policy.Previous };
    const Row = struct { latest: Stored, next_first: ?u64 = 7, request: ?replay_binding.Binding = null, want: Want };
    const answered: turn_policy.Previous = .{ .purpose = .assistant_response, .context_overflow = false, .turn_active = true, .same_input_prefix = false };
    const compacted: turn_policy.Previous = .{ .purpose = .compaction, .context_overflow = false, .turn_active = false, .same_input_prefix = true };
    var no_operation = base;
    no_operation.has_operation = false;
    var no_first = base;
    no_first.first_admission = null;
    var no_purpose = base;
    no_purpose.compaction = null;
    var overflowed = base;
    overflowed.resolution = "context_overflow";
    var overflowed_host = overflowed;
    overflowed_host.host = true;
    var finished_compaction = base;
    finished_compaction.compaction = true;
    finished_compaction.active = false;
    var running_compaction = finished_compaction;
    running_compaction.active = true;
    var host_summary = finished_compaction;
    host_summary.host = true;
    for ([_]Row{
        .{ .latest = base, .want = .{ .previous = answered } },
        .{ .latest = base, .request = model_b, .want = .{ .previous = answered } },
        .{ .latest = no_operation, .want = .corrupt },
        .{ .latest = no_first, .want = .corrupt },
        .{ .latest = no_purpose, .want = .corrupt },
        .{ .latest = overflowed, .want = .{ .previous = .{ .purpose = .assistant_response, .context_overflow = true, .turn_active = true, .same_input_prefix = false } } },
        .{ .latest = overflowed, .request = model_b, .want = .{ .previous = answered } },
        .{ .latest = overflowed_host, .request = model_b, .want = .{ .previous = answered } },
        .{ .latest = finished_compaction, .want = .{ .previous = compacted } },
        .{ .latest = finished_compaction, .next_first = null, .want = .{ .previous = .{ .purpose = .compaction, .context_overflow = false, .turn_active = false, .same_input_prefix = false } } },
        .{ .latest = finished_compaction, .next_first = 8, .want = .{ .previous = .{ .purpose = .compaction, .context_overflow = false, .turn_active = false, .same_input_prefix = false } } },
        .{ .latest = finished_compaction, .request = model_b, .want = .{ .previous = .{ .purpose = .assistant_response, .context_overflow = false, .turn_active = false, .same_input_prefix = false } } },
        .{ .latest = running_compaction, .next_first = null, .want = .{ .previous = .{ .purpose = .compaction, .context_overflow = false, .turn_active = true, .same_input_prefix = false } } },
        .{ .latest = host_summary, .request = model_b, .want = .{ .previous = compacted } },
        .{ .latest = host_summary, .request = other_wire, .want = .{ .previous = compacted } },
    }) |row| {
        const latest = row.latest.latest() catch |err| {
            try std.testing.expectEqual(error.CorruptStore, err);
            try std.testing.expectEqual(Want.corrupt, row.want);
            continue;
        };
        try std.testing.expectEqual(row.want, Want{ .previous = of(latest, row.next_first, row.request orelse model_a) });
    }
}
