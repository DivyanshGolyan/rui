const std = @import("std");
const tool_record = @import("tool_record.zig");
const Rejection = @import("configuration_admission.zig").Rejection;

pub fn beforeRead(child: bool, length: u64) ?Rejection {
    if (child) return .app_tools_on_child;
    return if (length > tool_record.app_tools.max_document_bytes) .app_tools_too_large else null;
}

pub const AppTools = union(enum) {
    rejected: Rejection,
    declared: tool_record.app_tools.Declaration,
};

pub fn declare(arena: std.mem.Allocator, bytes: []const u8, host_tool_set: *const tool_record.HostToolSet) AppTools {
    const declaration = switch (tool_record.app_tools.parse(arena, bytes)) {
        .refused => |refusal| return .{ .rejected = switch (refusal) {
            .invalid_app_tools => .invalid_app_tools,
            .app_tools_too_large => .app_tools_too_large,
            .invalid_app_tool_name => .invalid_app_tool_name,
            .duplicate_app_tool_name => .duplicate_app_tool_name,
            .app_tool_built_in_clash => .app_tool_built_in_clash,
            .invalid_app_tool_policy => .invalid_app_tool_policy,
        } },
        .declared => |declared| declared,
    };
    for (declaration.records) |*record| if (host_tool_set.find(record.name) != null) return .{ .rejected = .app_tool_host_clash };
    return .{ .declared = declaration };
}

test "a lane root declares app tools that parse and share no name with a Host tool; a child or an oversized document is refused before it is read" {
    const max = tool_record.app_tools.max_document_bytes;
    const before = [_]struct { bool, u64, ?Rejection }{
        .{ false, 0, null },
        .{ false, max, null },
        .{ false, max + 1, .app_tools_too_large },
        .{ true, 0, .app_tools_on_child },
        .{ true, max + 1, .app_tools_on_child },
    };
    for (before) |row| try std.testing.expectEqual(row[2], beforeRead(row[0], row[1]));

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ask = "[{\"name\":\"ask\",\"description\":\"Ask.\",\"input_schema\":{\"type\":\"object\"}}]";
    const lookup = "[{\"name\":\"lookup\",\"description\":\"Lookup.\",\"input_schema\":{\"type\":\"object\"}}]";
    const host = tool_record.built_in_tool_set;
    const ask_host = tool_record.app_tools.parse(arena, ask).declared.toolSet();
    const oversized = try arena.alloc(u8, max + 1);
    @memset(oversized, ' ');
    const rows = [_]struct { bytes: []const u8, host: *const tool_record.HostToolSet, want: ?Rejection }{
        .{ .bytes = "[]", .host = &host, .want = null },
        .{ .bytes = ask, .host = &host, .want = null },
        .{ .bytes = lookup, .host = &ask_host, .want = null },
        .{ .bytes = ask, .host = &ask_host, .want = .app_tool_host_clash },
        .{ .bytes = "{}", .host = &host, .want = .invalid_app_tools },
        .{ .bytes = "not json", .host = &host, .want = .invalid_app_tools },
        .{ .bytes = oversized, .host = &host, .want = .app_tools_too_large },
        .{ .bytes = "[{\"name\":\"no spaces\",\"description\":\"x\",\"input_schema\":{\"type\":\"object\"}}]", .host = &host, .want = .invalid_app_tool_name },
        .{ .bytes = "[{\"name\":\"ask\",\"description\":\"x\",\"input_schema\":{\"type\":\"object\"}},{\"name\":\"ask\",\"description\":\"y\",\"input_schema\":{\"type\":\"object\"}}]", .host = &host, .want = .duplicate_app_tool_name },
        .{ .bytes = "[{\"name\":\"bash\",\"description\":\"x\",\"input_schema\":{\"type\":\"object\"}}]", .host = &host, .want = .app_tool_built_in_clash },
        .{ .bytes = "[{\"name\":\"ask\",\"description\":\"x\",\"input_schema\":{\"type\":\"object\"},\"replay\":\"sometimes\"}]", .host = &host, .want = .invalid_app_tool_policy },
    };
    for (rows) |row| {
        errdefer std.debug.print("app tools: {s}\n", .{row.bytes[0..@min(row.bytes.len, 64)]});
        switch (declare(arena, row.bytes, row.host)) {
            .rejected => |code| try std.testing.expectEqual(row.want, code),
            .declared => try std.testing.expectEqual(@as(?Rejection, null), row.want),
        }
    }
}
