const std = @import("std");

pub const Kind = union(enum) { text: usize, choice: usize, content, tools, decimal_policy, app_tools };
pub const Create = enum { optional, must_value };
pub const Cli = struct {
    name: []const u8,
    group: enum { binding, settings } = .settings,
    on_start: bool = true,
};
pub const child_tool_limit = "A requested tool is outside this child Session's initial grant. Nothing was changed.";
pub const child_permission_limit = "This child Session's initial grant requires approval. Nothing was changed.";
pub const loaded_tools_label = "rui/core/configure/loaded-tools/v1";
pub const Entry = struct {
    field: []const u8,
    spec: []const u8,
    kind: Kind,
    nullable: bool = false,
    json_object: bool = false,
    create: Create = .optional,
    changeable: bool = true,
    cli: ?Cli,
    digest: union(enum) { always, tagged: []const u8, v1_content: []const u8 } = .always,
    column: []const u8,
    beside: bool = false,
    revision_tag: ?u8,
};

pub const entries = [_]Entry{
    .{ .field = "workspace", .spec = "workspace", .kind = .{ .text = 4096 }, .changeable = false, .cli = .{ .name = "workspace" }, .column = "workspace", .revision_tag = null },
    .{ .field = "provider", .spec = "connection", .kind = .{ .choice = 16 }, .changeable = true, .cli = .{ .name = "connection", .group = .binding }, .column = "provider", .revision_tag = 0 },
    .{ .field = "model", .spec = "model", .kind = .{ .text = 256 }, .create = .must_value, .changeable = true, .cli = .{ .name = "model", .group = .binding }, .column = "model", .revision_tag = 1 },
    .{ .field = "instructions", .spec = "instructions", .kind = .content, .cli = .{ .name = "instructions", .on_start = false }, .column = "instructions_content_id", .revision_tag = 2 },
    .{ .field = "tools", .spec = "tools", .kind = .tools, .cli = .{ .name = "tools" }, .column = "tool_set_id", .revision_tag = 3 },
    .{ .field = "loaded_tools", .spec = "loadedTools", .kind = .tools, .cli = .{ .name = "loaded-tools" }, .digest = .{ .tagged = loaded_tools_label }, .column = "loaded_tool_set_id", .revision_tag = 4 },
    .{ .field = "permission_mode", .spec = "permissionMode", .kind = .{ .choice = 16 }, .cli = .{ .name = "permission-mode" }, .column = "permission_mode", .revision_tag = 5 },
    .{ .field = "output_schema", .spec = "outputSchema", .kind = .content, .json_object = true, .nullable = true, .cli = .{ .name = "output-schema", .on_start = false }, .column = "output_schema_content_id", .revision_tag = 6 },
    .{ .field = "compaction_trigger", .spec = "compactAt", .kind = .decimal_policy, .nullable = true, .cli = .{ .name = "compaction-trigger" }, .column = "compaction_trigger", .revision_tag = 7 },
    .{ .field = "output_reservation", .spec = "outputReservation", .kind = .decimal_policy, .nullable = true, .cli = .{ .name = "output-reservation" }, .column = "output_reservation", .revision_tag = 8 },
    .{ .field = "reasoning_effort", .spec = "effort", .kind = .{ .choice = 16 }, .nullable = true, .cli = .{ .name = "reasoning-effort" }, .column = "reasoning_effort", .revision_tag = 9 },
    .{ .field = "label", .spec = "label", .kind = .{ .text = 100 }, .nullable = true, .cli = .{ .name = "label" }, .column = "label", .revision_tag = 10 },
    .{ .field = "app_tools", .spec = "appTools", .kind = .app_tools, .nullable = true, .cli = null, .digest = .{ .v1_content = "rui/core/configure/app-tools/v1" }, .column = "app_tool_set_id", .revision_tag = 12 },
    .{ .field = "compaction_instructions", .spec = "compactionInstructions", .kind = .content, .nullable = true, .cli = .{ .name = "compaction-instructions", .on_start = false }, .digest = .{ .v1_content = "rui/core/configure/compaction-instructions/v1" }, .column = "compaction_instructions_content_id", .beside = true, .revision_tag = 13 },
    .{ .field = "metadata", .spec = "metadata", .kind = .content, .json_object = true, .nullable = true, .cli = null, .digest = .{ .v1_content = "rui/core/configure/metadata/v1" }, .column = "metadata_content_id", .beside = true, .revision_tag = 14 },
};

pub fn cliName(comptime field: []const u8) []const u8 {
    for (entries) |entry| if (std.mem.eql(u8, entry.field, field)) {
        return (entry.cli orelse @compileError("setting has no CLI option: " ++ field)).name;
    };
    @compileError("unknown Session setting: " ++ field);
}

pub const relations = [_]Entry{
    .{ .field = "parent", .spec = "parent", .kind = .{ .text = 6 }, .changeable = false, .cli = null, .digest = .{ .tagged = "rui/core/configure/parent/v1" }, .column = "parent_ref", .revision_tag = null },
};
pub const spec_entries = entries ++ relations;

pub const refused_tag = 11;

pub const revision_fields = blk: {
    var len: usize = refused_tag + 1;
    for (entries) |entry| if (entry.revision_tag) |tag| {
        len = @max(len, @as(usize, tag) + 1);
    };
    var names: [len]?[]const u8 = @splat(null);
    names[refused_tag] = "reasoning_effort_refused";
    for (entries) |entry| {
        if ((entry.revision_tag != null) != entry.changeable) @compileError("a setting has a revision tag exactly when it can change: " ++ entry.field);
        const tag = entry.revision_tag orelse continue;
        if (names[tag]) |taken| @compileError(std.fmt.comptimePrint("revision tag {d} is both {s} and {s}", .{ tag, taken, entry.field }));
        names[tag] = entry.field;
    }
    var dense: [len][]const u8 = undefined;
    for (names, &dense, 0..) |name, *field, tag| field.* = name orelse @compileError(std.fmt.comptimePrint("revision tag {d} is unused", .{tag}));
    const final = dense;
    break :blk &final;
};

pub const SessionField = blk: {
    const Tag = std.math.IntFittingRange(0, revision_fields.len - 1);
    var values: [revision_fields.len]Tag = undefined;
    for (&values, 0..) |*value, i| value.* = @intCast(i);
    break :blk @Enum(Tag, .exhaustive, revision_fields, &values);
};

pub const revision_fields_cte = std.fmt.comptimePrint("revision_fields(bit,weight) AS (SELECT 0,1 UNION ALL SELECT bit+1,weight*2 FROM revision_fields WHERE bit<{d})", .{revision_fields.len - 1});

pub fn revisionFieldNameSql(comptime bit: []const u8) []const u8 {
    comptime {
        var sql: []const u8 = "CASE " ++ bit;
        for (revision_fields, 0..) |field, index| sql = sql ++ std.fmt.comptimePrint(" WHEN {d} THEN '{s}'", .{ index, field });
        return sql ++ " END";
    }
}

test "Session settings revision tags retain persisted names ordinals and backing type" {
    const persisted = [_][]const u8{
        "provider",      "model",                   "instructions",       "tools",            "loaded_tools", "permission_mode",
        "output_schema", "compaction_trigger",      "output_reservation", "reasoning_effort", "label",        "reasoning_effort_refused",
        "app_tools",     "compaction_instructions", "metadata",
    };
    const actual = @typeInfo(SessionField).@"enum";
    try std.testing.expect(actual.tag_type == u4);
    try std.testing.expectEqual(persisted.len, actual.field_names.len);
    inline for (persisted, actual.field_names, actual.field_values, 0..) |name, field, value, tag| {
        try std.testing.expectEqualStrings(name, field);
        try std.testing.expectEqual(tag, value);
    }
}

test "creation metadata requires only model and keeps Host defaults optional" {
    inline for (entries) |entry| {
        try std.testing.expectEqual(if (std.mem.eql(u8, entry.field, "model")) Create.must_value else Create.optional, entry.create);
    }
}
