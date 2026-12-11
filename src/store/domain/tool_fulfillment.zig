const std = @import("std");
const rules = @import("../rules/rule.zig");
const rsql = @import("../rsql.zig");
const store_schema = @import("../schema.zig");

pub fn position(comptime call: []const u8, comptime action: []const u8) rules.Expr {
    return rules.of("coalesce({call}.acceptance_position,{action}.background_position,{action}.acceptance_position)", .{ .call = call, .action = action });
}

pub fn content(comptime call: []const u8, comptime action: []const u8) rules.Expr {
    return rules.of("coalesce({call}.rejection_content_id,{action}.background_content_id,{action}.resolution_content_id)", .{ .call = call, .action = action });
}

pub fn actionPosition(comptime action: []const u8) rules.Expr {
    return rules.of("coalesce({action}.background_position,{action}.acceptance_position)", .{ .action = action });
}

pub fn actionContent(comptime action: []const u8) rules.Expr {
    return rules.of("coalesce({action}.background_content_id,{action}.resolution_content_id)", .{ .action = action });
}

pub fn resolutionPublication(comptime action: []const u8, comptime publication: rules.Expr) rules.Expr {
    return rules.of("CASE WHEN {action}.acceptance_position={position} THEN {publication} END", .{ .action = action, .position = actionPosition(action), .publication = publication });
}

pub const group_entry = rsql.Write(.{
    .loop_debt = true,
    .sql = "INSERT INTO conversation_entry(session_ref,session_position,entry_kind,turn_id,source_operation_id,recorded_at) " ++
        "SELECT op.session_ref,?3,7,op.turn_id,op.operation_id,@now FROM model_call op " ++
        "WHERE op.operation_id=?2 AND op.session_ref=@session(?1) AND " ++ store_schema.resolutionIs("op.resolution_code", .tool_proposals) ++ " " ++
        "AND NOT EXISTS(SELECT 1 FROM model_output_item tool_call LEFT JOIN action_operation action " ++
        "ON action.parent_operation_id=tool_call.operation_id AND action.call_ordinal=tool_call.call_ordinal AND action.session_ref=op.session_ref " ++
        "WHERE tool_call.operation_id=op.operation_id AND tool_call.session_ref=op.session_ref AND tool_call.item_kind=3 " ++
        "AND (" ++ rules.render(position("tool_call", "action")) ++ " IS NULL OR " ++ rules.render(position("tool_call", "action")) ++ ">?3))",
    .Args = struct { session: rsql.SessionHead, operation: u64, position: u64 },
    .expect = .{ .at_most = 1 },
});

const closed_group_entry = rsql.Write(.{
    .sql = "INSERT INTO conversation_entry(session_ref,session_position,entry_kind,turn_id,source_operation_id,recorded_at) VALUES(@session(?1),?2,7,?3,?4,@now)",
    .Args = struct { session: rsql.SessionHead, position: u64, turn_id: u64, operation: u64 },
    .expect = .{ .exact = .{ .rows = 1, .otherwise = error.CorruptStore } },
});

pub fn placeGroup(r: anytype, positions: anytype, operation: u64, position: u64) void {
    const group = positions.claim.group(operation) orelse return r.write(group_entry, .{ .session = positions.head, .operation = operation, .position = position });
    switch (group) {
        .open => {},
        .closed => |turn_id| r.write(closed_group_entry, .{ .session = positions.head, .position = position, .turn_id = turn_id, .operation = operation }),
    }
}

test "tool-fulfillment rules render the text the fulfillment statements were built from" {
    try std.testing.expectEqualStrings("coalesce(c.acceptance_position,a.background_position,a.acceptance_position)", comptime rules.render(position("c", "a")));
    try std.testing.expectEqualStrings("coalesce(c.rejection_content_id,a.background_content_id,a.resolution_content_id)", comptime rules.render(content("c", "a")));
    try std.testing.expectEqualStrings("coalesce(a.background_position,a.acceptance_position)", comptime rules.render(actionPosition("a")));
    try std.testing.expectEqualStrings("coalesce(a.background_content_id,a.resolution_content_id)", comptime rules.render(actionContent("a")));
    try std.testing.expectEqualStrings("CASE WHEN a.acceptance_position=coalesce(a.background_position,a.acceptance_position) THEN p.publication END", comptime rules.render(resolutionPublication("a", rules.of("p.publication", .{}))));
}
