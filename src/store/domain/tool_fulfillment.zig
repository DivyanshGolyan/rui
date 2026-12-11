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

/// The history row of a tool group: one per model call whose calls all have a fulfillment
/// position, at the newest of them. Queued after each write that takes a fulfillment position;
/// it lands only when that position completed the group.
pub const group_entry = rsql.Write(.{
    .loop_debt = true,
    .sql = "INSERT INTO conversation_entry(session_ref,session_position,entry_kind,turn_id,source_operation_id,recorded_at) " ++
        "SELECT op.session_ref,max(" ++ rules.render(position("tool_call", "action")) ++ "),7,op.turn_id,op.operation_id,@now " ++
        "FROM model_call op JOIN model_output_item tool_call ON tool_call.operation_id=op.operation_id AND tool_call.session_ref=op.session_ref AND tool_call.item_kind=3 " ++
        "LEFT JOIN action_operation action ON action.parent_operation_id=tool_call.operation_id AND action.call_ordinal=tool_call.call_ordinal AND action.session_ref=op.session_ref " ++
        "WHERE (op.operation_id IN (SELECT operation_id FROM model_output_item @index(model_output_call_acceptance) WHERE session_ref=@session(?1) AND acceptance_position=?2) " ++
        "OR op.operation_id IN (SELECT parent_operation_id FROM action_operation @index(action_operation_acceptance) WHERE session_ref=@session(?1) AND acceptance_position=?2 AND background_position IS NULL) " ++
        "OR op.operation_id IN (SELECT parent_operation_id FROM action_operation @index(action_operation_background) WHERE session_ref=@session(?1) AND background_position=?2)) " ++
        "AND op.session_ref=@session(?1) AND " ++ store_schema.resolutionIs("op.resolution_code", .tool_proposals) ++ " " ++
        "GROUP BY op.operation_id,op.session_ref,op.turn_id " ++
        "HAVING count(" ++ rules.render(position("tool_call", "action")) ++ ")=count(*) AND max(" ++ rules.render(position("tool_call", "action")) ++ ")=?2 LIMIT 1",
    .Args = struct { session: rsql.SessionHead, position: u64 },
    .expect = .{ .at_most = 1 },
});

test "tool-fulfillment rules render the text the fulfillment statements were built from" {
    try std.testing.expectEqualStrings("coalesce(c.acceptance_position,a.background_position,a.acceptance_position)", comptime rules.render(position("c", "a")));
    try std.testing.expectEqualStrings("coalesce(c.rejection_content_id,a.background_content_id,a.resolution_content_id)", comptime rules.render(content("c", "a")));
    try std.testing.expectEqualStrings("coalesce(a.background_position,a.acceptance_position)", comptime rules.render(actionPosition("a")));
    try std.testing.expectEqualStrings("coalesce(a.background_content_id,a.resolution_content_id)", comptime rules.render(actionContent("a")));
    try std.testing.expectEqualStrings("CASE WHEN a.acceptance_position=coalesce(a.background_position,a.acceptance_position) THEN p.publication END", comptime rules.render(resolutionPublication("a", rules.of("p.publication", .{}))));
}
