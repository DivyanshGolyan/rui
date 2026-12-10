const std = @import("std");
const command_input = @import("command_input.zig");

pub const MetadataAction = enum(u2) { preserve, import_requested, clear, inherit_parent };

pub fn metadataAction(created: bool, inherits_parent: bool, requested: command_input.FieldState) MetadataAction {
    return switch (requested) {
        .value => .import_requested,
        .explicit_null => .clear,
        .omitted => if (!created) .preserve else if (inherits_parent) .inherit_parent else .clear,
    };
}

pub const ToolSetFacts = struct {
    creating: bool,
    tools: command_input.FieldState,
    loaded_tools: command_input.FieldState,
    app_tools: command_input.FieldState,
    declares_apps: bool,
    declared_set: ?u64,
    lane_set: u64,
};

pub fn ToolSetWrites(comptime Loaded: type) type {
    return struct {
        app_set: u64,
        tools: bool,
        loaded: union(enum) { select: Loaded, clear, keep },
        app_tools: bool,
    };
}

pub fn toolSetWrites(comptime Loaded: type, facts: ToolSetFacts, selected: ?Loaded) ToolSetWrites(Loaded) {
    return .{
        .app_set = if (facts.declares_apps) facts.declared_set orelse 0 else facts.lane_set,
        .tools = facts.creating or facts.tools == .value,
        .loaded = if (selected) |loaded|
            .{ .select = loaded }
        else if (facts.creating or facts.loaded_tools == .value or facts.tools == .value)
            .clear
        else
            .keep,
        .app_tools = facts.app_tools != .omitted,
    };
}

test "a created child with no metadata of its own inherits its parent's, and every other request keeps, imports or clears" {
    const rows = [_]struct { bool, bool, command_input.FieldState, MetadataAction }{
        .{ true, true, .omitted, .inherit_parent },
        .{ true, false, .omitted, .clear },
        .{ false, false, .omitted, .preserve },
        .{ false, true, .omitted, .preserve },
        .{ true, true, .explicit_null, .clear },
        .{ true, false, .explicit_null, .clear },
        .{ false, false, .explicit_null, .clear },
        .{ false, true, .explicit_null, .clear },
        .{ true, true, .value, .import_requested },
        .{ true, false, .value, .import_requested },
        .{ false, false, .value, .import_requested },
        .{ false, true, .value, .import_requested },
    };
    for (rows) |row| try std.testing.expectEqual(row[3], metadataAction(row[0], row[1], row[2]));
}

test "a configuration writes its tool sets over the declared or lane apps, and clears its loaded set when it names tools without a loaded selection" {
    const Row = struct { facts: ToolSetFacts, selected: ?u8 = null, want: ToolSetWrites(u8) };
    const base: ToolSetFacts = .{ .creating = false, .tools = .omitted, .loaded_tools = .omitted, .app_tools = .omitted, .declares_apps = false, .declared_set = null, .lane_set = 9 };
    var rows: [12]Row = undefined;
    rows[0] = .{ .facts = base, .want = .{ .app_set = 9, .tools = false, .loaded = .keep, .app_tools = false } };
    rows[1] = .{ .facts = base, .want = .{ .app_set = 9, .tools = true, .loaded = .clear, .app_tools = false } };
    rows[1].facts.creating = true;
    rows[2] = .{ .facts = base, .want = .{ .app_set = 9, .tools = true, .loaded = .clear, .app_tools = false } };
    rows[2].facts.tools = .value;
    rows[3] = .{ .facts = base, .want = .{ .app_set = 9, .tools = false, .loaded = .clear, .app_tools = false } };
    rows[3].facts.loaded_tools = .value;
    rows[4] = .{ .facts = base, .want = .{ .app_set = 9, .tools = false, .loaded = .keep, .app_tools = false } };
    rows[4].facts.loaded_tools = .explicit_null;
    rows[5] = .{ .facts = base, .selected = 3, .want = .{ .app_set = 9, .tools = false, .loaded = .{ .select = 3 }, .app_tools = false } };
    rows[6] = .{ .facts = base, .selected = 5, .want = .{ .app_set = 9, .tools = true, .loaded = .{ .select = 5 }, .app_tools = false } };
    rows[6].facts.creating = true;
    rows[7] = .{ .facts = base, .want = .{ .app_set = 0, .tools = false, .loaded = .keep, .app_tools = true } };
    rows[7].facts.declares_apps = true;
    rows[7].facts.app_tools = .value;
    rows[8] = .{ .facts = base, .want = .{ .app_set = 4, .tools = false, .loaded = .keep, .app_tools = true } };
    rows[8].facts.declares_apps = true;
    rows[8].facts.declared_set = 4;
    rows[8].facts.app_tools = .value;
    rows[9] = .{ .facts = base, .want = .{ .app_set = 9, .tools = false, .loaded = .keep, .app_tools = true } };
    rows[9].facts.app_tools = .explicit_null;
    rows[10] = .{ .facts = base, .want = .{ .app_set = 9, .tools = false, .loaded = .keep, .app_tools = false } };
    rows[10].facts.declared_set = 4;
    rows[11] = .{ .facts = base, .want = .{ .app_set = 9, .tools = false, .loaded = .keep, .app_tools = false } };
    rows[11].facts.tools = .explicit_null;
    for (rows) |row| {
        const got = toolSetWrites(u8, row.facts, row.selected);
        try std.testing.expectEqual(row.want.app_set, got.app_set);
        try std.testing.expectEqual(row.want.tools, got.tools);
        try std.testing.expectEqual(row.want.loaded, got.loaded);
        try std.testing.expectEqual(row.want.app_tools, got.app_tools);
    }
}
