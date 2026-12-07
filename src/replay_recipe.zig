const std = @import("std");
const replay_binding = @import("replay_binding.zig");

pub const Writer = @import("turn_policy.zig").Writer;

/// The output item that carries a base, which decides when it replays.
fn baseItem(writer: Writer) replay_binding.Kind {
    return switch (writer) {
        .provider => .compaction,
        .host => .message,
    };
}

pub const Base = struct {
    position: u64,
    floor: u64,
    binding: replay_binding.Binding,
    writer: Writer,

    /// Whether a base its `writer` wrote at `producer` replays into `request`: a Host summary replays on any binding.
    pub fn replays(writer: Writer, producer: replay_binding.Binding, request: replay_binding.Binding) bool {
        return replay_binding.decide(baseItem(writer), producer, request, .selected_base) != .omit;
    }
};

pub const Recipe = struct {
    frontier: u64 = 0,
    floor: u64 = 0,

    pub fn select(request: replay_binding.Binding, candidate: ?Base, own_floor: u64) Recipe {
        const base = candidate orelse return .{ .floor = own_floor };
        if (!Base.replays(base.writer, base.binding, request)) return .{ .floor = own_floor };
        return .{ .frontier = base.position, .floor = @max(own_floor, base.floor) };
    }

    pub fn floorSql(comptime same_binding: []const u8, comptime base_floor: []const u8, comptime own_floor: []const u8) []const u8 {
        return "max(coalesce(" ++ own_floor ++ ",0),CASE WHEN " ++ same_binding ++ " THEN coalesce(" ++ base_floor ++ ",0) ELSE 0 END)";
    }

    pub fn anchorSql(comptime same_binding: []const u8, comptime anchor: []const u8) []const u8 {
        return "CASE WHEN " ++ same_binding ++ " THEN coalesce(" ++ anchor ++ ",0) ELSE 0 END";
    }

    pub fn measuredBy(recipe: Recipe, measured: Recipe) bool {
        return recipe.frontier == measured.frontier and recipe.floor == measured.floor;
    }
};

test "replay recipe selects only compatible bases and compares effective floors" {
    const wire: replay_binding.Wire = .{ .connection = @import("connection.zig").Name.parse("marlin").?, .dialect = .openai_responses };
    const base: Base = .{ .position = 10, .floor = 4, .binding = .{ .wire = wire, .model = "a" }, .writer = .provider };
    const selected = Recipe.select(.{ .wire = wire, .model = "a" }, base, 0);
    try std.testing.expectEqual(Recipe{ .frontier = 10, .floor = 4 }, selected);
    try std.testing.expectEqual(Recipe{}, Recipe.select(.{ .wire = wire, .model = "b" }, base, 0));
    try std.testing.expectEqual(Recipe{ .floor = 6 }, Recipe.select(.{ .wire = wire, .model = "b" }, base, 6));
    try std.testing.expect(selected.measuredBy(Recipe.select(.{ .wire = wire, .model = "a" }, base, 4)));
    try std.testing.expect(!selected.measuredBy(Recipe.select(.{ .wire = wire, .model = "a" }, base, 6)));
    try std.testing.expect(!selected.measuredBy(Recipe.select(.{ .wire = wire, .model = "a" }, null, 4)));
    try std.testing.expect(Recipe.select(.{ .wire = wire, .model = "b" }, base, 0).measuredBy(.{}));
}

test "a Host-written base is selected under every binding a provider base is lost to" {
    const Name = @import("connection.zig").Name;
    const producer: replay_binding.Binding = .{ .wire = .{ .connection = Name.parse("marlin").?, .dialect = .openai_responses }, .model = "a" };
    const requests = [_]replay_binding.Binding{
        producer,
        .{ .wire = producer.wire, .model = "b" },
        .{ .wire = .{ .connection = Name.parse("codex").?, .dialect = .openai_responses }, .model = "a" },
        .{ .wire = .{ .connection = Name.parse("marlin").?, .dialect = .anthropic_messages }, .model = "a" },
    };
    for (requests, 0..) |request, index| for ([_]Writer{ .provider, .host }) |writer| {
        const base: Base = .{ .position = 10, .floor = 4, .binding = producer, .writer = writer };
        const kept = writer == .host or index == 0;
        const expected: Recipe = if (kept) .{ .frontier = 10, .floor = 6 } else .{ .floor = 6 };
        try std.testing.expectEqual(expected, Recipe.select(request, base, 6));
    };
}
